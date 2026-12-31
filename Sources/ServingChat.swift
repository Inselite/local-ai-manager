import Foundation
import CoreFoundation

/// Validated text-only OpenAI requests. Client data never chooses an endpoint,
/// template, model path, cache namespace, or inference policy.
struct ServingChat: Sendable {
    let model: String
    let thinking: BenchmarkSuite.Thinking
    let requestedThinking: Bool
    private let body: Data
    private let streaming: Bool
    private let requestedTokens: Int?
    private let includeUsage: Bool
    private let now: @Sendable () -> UInt64
    private let transport: any BenchmarkStreamTransport
    static let maximumRequestBytes = 1024 * 1024
    static let maximumResponseBytes = 8 * 1024 * 1024

    init(_ data: Data, agent: Bool = false) throws {
        try self.init(data, transport: ServingChatURLTransport(), agent: agent)
    }

    init(_ data: Data, transport: any BenchmarkStreamTransport, agent: Bool = false,
         now: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) throws {
        guard !data.isEmpty, data.count <= Self.maximumRequestBytes,
              var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ServingError.invalid("Expected a bounded JSON chat request.")
        }
        requestedThinking = agent && object["reasoning_effort"] != nil
        if agent, let effort = object.removeValue(forKey: "reasoning_effort") {
            switch effort as? String {
            // OMP encodes off as minimal for generic OpenAI-compatible models.
            case "none", "off", "minimal": thinking = .off
            case "low", "medium": thinking = .low
            case "high": thinking = .high
            case "xhigh", "max": thinking = .xhigh
            default: throw ServingError.invalid("Unsupported reasoning effort.")
            }
        } else { thinking = .off }
        if agent {
            // OMP adds this flag to Qwen requests even in OpenAI mode. Consume
            // only that boolean; template selection stays under server control.
            if let options = object["chat_template_kwargs"] as? [String: Any],
               options.count == 1, let preserve = options["preserve_thinking"] {
                _ = try ChatInput.bool(preserve)
                object.removeValue(forKey: "chat_template_kwargs")
            }
            // Both clients can request a larger budget for a compaction summary.
            for key in ["max_tokens", "max_completion_tokens"] {
                if let value = object[key] { object[key] = min(2048, try ChatInput.integer(value, range: 1...1_048_576)) }
            }
            if let store = object["store"], try !ChatInput.bool(store) { object.removeValue(forKey: "store") }
        }
        try ChatInput.keys(object, ["model", "messages", "stream", "stream_options", "max_tokens", "max_completion_tokens",
                                    "tools", "tool_choice", "parallel_tool_calls", "response_format", "n", "temperature"])
        guard let model = object["model"] as? String, !model.isEmpty, model.utf8.count <= 64,
              !model.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw ServingError.invalid("A model alias is required.")
        }
        self.model = model
        if let temperature = object["temperature"] {
            guard let number = temperature as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue == 0 else {
                throw ServingError.invalid("Temperature must match the selected measured policy.")
            }
        }
        streaming = try object["stream"].map { try ChatInput.bool($0) } ?? false
        if let n = object["n"] { guard try ChatInput.integer(n, range: 1...1) == 1 else { throw ServingError.invalid("Only one choice is supported.") } }
        guard object["max_tokens"] == nil || object["max_completion_tokens"] == nil else {
            throw ServingError.invalid("Specify only one output token limit.")
        }
        requestedTokens = try (object["max_tokens"] ?? object["max_completion_tokens"]).map {
            try ChatInput.integer($0, range: 1...2048)
        }
        object.removeValue(forKey: "max_completion_tokens")
        if let options = object["stream_options"] {
            guard streaming, let options = options as? [String: Any] else { throw ServingError.invalid("Invalid stream options.") }
            try ChatInput.keys(options, ["include_usage"])
            if let value = options["include_usage"] { _ = try ChatInput.bool(value) }
        }
        includeUsage = (object["stream_options"] as? [String: Any])?["include_usage"] as? Bool ?? false
        object["messages"] = try ChatInput.messages(object["messages"], agent: agent)
        let names = try ChatInput.tools(object["tools"])
        if let choice = object["tool_choice"] {
            if let choice = choice as? String {
                guard ["none", "auto", "required"].contains(choice), choice == "none" || !names.isEmpty else {
                    throw ServingError.invalid("Invalid tool choice.")
                }
            } else if let choice = choice as? [String: Any], choice["type"] as? String == "function",
                      let function = choice["function"] as? [String: Any], let name = function["name"] as? String,
                      names.contains(name) {
                try ChatInput.keys(choice, ["type", "function"])
                try ChatInput.keys(function, ["name"])
            } else { throw ServingError.invalid("Only declared function tools are supported.") }
        }
        if let parallel = object["parallel_tool_calls"] {
            guard try ChatInput.bool(parallel) == false else { throw ServingError.invalid("Parallel tool calls are not supported.") }
        }
        if !names.isEmpty { object["parallel_tool_calls"] = false }
        if let format = object["response_format"] { try ChatInput.format(format) }
        object["stream"] = streaming
        body = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        self.transport = transport
        self.now = now
    }

    func send(profile: RuntimeProfile, modelID: String, settings: BenchmarkSuite.Settings,
              progress: (@Sendable (Double) async -> Void)? = nil,
              output: @escaping ServingOutput) async throws {
        try Task.checkCancellation()
        let request = try request(profile: profile, modelID: modelID, settings: settings)
        let parser = ServingChatResponse(model: model, modelID: modelID, profile: profile, streaming: streaming,
                                         maxTokens: requestedTokens ?? settings.maxTokens, includeUsage: includeUsage,
                                         start: now(), now: now, progress: progress, output: output)
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    try await transport.stream(request, maximumResponseBytes: Self.maximumResponseBytes) { event in
                        try Task.checkCancellation()
                        try await parser.receive(event)
                    }
                    try await parser.finish()
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: 300_000_000_000)
                    throw ServingError.upstream
                }
                defer { group.cancelAll() }
                _ = try await group.next()
            }
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            if case ServingError.invalidContext = error {
                throw ServingError.invalid("Maximum context length exceeded. Compact the conversation or start a new session.")
            }
            throw ServingError.upstream
        }
    }

    // Internal so fixtures inspect the actual policy-bearing request without a socket.
    func request(profile: RuntimeProfile, modelID: String, settings: BenchmarkSuite.Settings) throws -> URLRequest {
        guard [.splash, .llamaCPP, .ollama, .mlx, .rapidMLX].contains(profile.engine),
              let parts = URLComponents(url: profile.endpoint, resolvingAgainstBaseURL: false), parts.scheme == "http",
              ["127.0.0.1", "::1", "[::1]"].contains(parts.host ?? ""),
              let port = parts.port, (1...65535).contains(port), parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, ["", "/"].contains(parts.percentEncodedPath),
              !modelID.isEmpty, modelID.utf8.count <= 4096,
              !modelID.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let context = profile.context, context > settings.maxTokens, context <= 1_048_576,
              (96...2048).contains(settings.maxTokens), settings.prefix == .shared || profile.engine == .splash else {
            throw ServingError.upstream
        }
        if let requestedTokens, requestedTokens > settings.maxTokens {
            throw ServingError.invalid("The output token limit exceeds the selected measured policy.")
        }
        var object = try JSONSerialization.jsonObject(with: body) as! [String: Any]
        object["model"] = modelID
        object["max_tokens"] = requestedTokens ?? settings.maxTokens
        object["temperature"] = 0
        object["reasoning_effort"] = settings.thinking == .off ? "none" : settings.thinking.rawValue
        object["chat_template_kwargs"] = ["enable_thinking": settings.thinking != .off]
        // Request authoritative output counts for dashboard metrics, but relay
        // usage only when the client explicitly opted in.
        if streaming { object["stream_options"] = ["include_usage": true] }
        if profile.engine == .llamaCPP {
            object["cache_prompt"] = true
            object["prompt_hints"] = false
        } else if profile.engine == .splash {
            // A shared salt belongs to this private launch, never to client input.
            object["cache_salt"] = settings.prefix == .isolated ? UUID().uuidString : profile.id
        }
        var endpoint = parts
        endpoint.path = "/v1/chat/completions"
        guard let url = endpoint.url else { throw ServingError.upstream }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 120)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(streaming ? "text/event-stream" : "application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return request
    }
}

private enum ChatInput {
    static func keys(_ object: [String: Any], _ allowed: Set<String>) throws {
        guard object.keys.allSatisfy(allowed.contains) else { throw ServingError.invalid("Unsupported chat request field.") }
    }
    static func bool(_ value: Any) throws -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            throw ServingError.invalid("Expected a JSON boolean.")
        }
        return number.boolValue
    }
    static func integer(_ value: Any, range: ClosedRange<Int>) throws -> Int {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, number.doubleValue.rounded(.towardZero) == number.doubleValue,
              number.doubleValue >= Double(range.lowerBound), number.doubleValue <= Double(range.upperBound) else {
            throw ServingError.invalid("Invalid numeric chat limit.")
        }
        return number.intValue
    }
    static func identifier(_ value: Any?, maximum: Int = 64) throws -> String {
        guard let name = value as? String, !name.isEmpty, name.utf8.count <= maximum,
              name.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 95 || $0 == 45 }) else {
            throw ServingError.invalid("Invalid function or tool identifier.")
        }
        return name
    }
    static func text(_ value: Any?) throws -> String {
        if let text = value as? String, text.utf8.count <= 512 * 1024 { return text }
        if let blocks = value as? [[String: Any]], blocks.count <= 128 {
            var result = ""
            for block in blocks {
                try keys(block, ["type", "text"])
                guard block["type"] as? String == "text", let text = block["text"] as? String else {
                    throw ServingError.invalid("Only text message content is supported.")
                }
                result += text
                guard result.utf8.count <= 512 * 1024 else { throw ServingError.invalid("Message content is too large.") }
            }
            return result
        }
        throw ServingError.invalid("Only text message content is supported.")
    }
    static func messages(_ value: Any?, agent: Bool) throws -> [[String: Any]] {
        guard let messages = value as? [[String: Any]], !messages.isEmpty, messages.count <= 512 else {
            throw ServingError.invalid("A bounded message transcript is required.")
        }
        var pending = Set<String>()
        var seen = Set<String>()
        var normalized: [[String: Any]] = []
        for var message in messages {
            if agent, message["role"] as? String == "assistant" {
                // Prior reasoning is not a user-visible reply. Never turn it into prompt text.
                for key in ["reasoning", "reasoning_content"] where message[key] is String || message[key] is NSNull {
                    message.removeValue(forKey: key)
                }
            }
            try keys(message, ["role", "content", "name", "tool_calls", "tool_call_id"])
            guard let role = message["role"] as? String, ["system", "developer", "user", "assistant", "tool"].contains(role) else {
                throw ServingError.invalid("Unsupported message role.")
            }
            if let name = message["name"] { _ = try identifier(name) }
            if role == "assistant", message["tool_calls"] is NSNull { message.removeValue(forKey: "tool_calls") }
            if role == "tool" {
                let id = try identifier(message["tool_call_id"], maximum: 128)
                guard pending.remove(id) != nil, message["tool_calls"] == nil else { throw ServingError.invalid("Tool results must match pending function calls.") }
                message["content"] = try text(message["content"])
            } else {
                guard pending.isEmpty, message["tool_call_id"] == nil else { throw ServingError.invalid("Missing tool results in transcript.") }
                if let calls = message["tool_calls"] {
                    guard role == "assistant", let calls = calls as? [[String: Any]], !calls.isEmpty, calls.count <= 16 else {
                        throw ServingError.invalid("Invalid assistant function calls.")
                    }
                    for call in calls {
                        try keys(call, ["id", "type", "function"])
                        let id = try identifier(call["id"], maximum: 128)
                        guard seen.insert(id).inserted, call["type"] as? String == "function", let function = call["function"] as? [String: Any] else {
                            throw ServingError.invalid("Invalid assistant function calls.")
                        }
                        try keys(function, ["name", "arguments"])
                        _ = try identifier(function["name"])
                        guard let arguments = function["arguments"] as? String, arguments.utf8.count <= 128 * 1024,
                              (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) is [String: Any] else {
                            throw ServingError.invalid("Function arguments must be a JSON object string.")
                        }
                        pending.insert(id)
                    }
                    if message["content"] == nil || message["content"] is NSNull { message["content"] = NSNull() }
                    else { message["content"] = try text(message["content"]) }
                } else { message["content"] = try text(message["content"]) }
            }
            normalized.append(message)
        }
        guard pending.isEmpty else { throw ServingError.invalid("Missing tool results in transcript.") }
        return normalized
    }
    static func tools(_ value: Any?) throws -> Set<String> {
        guard let value else { return [] }
        guard let tools = value as? [[String: Any]], !tools.isEmpty, tools.count <= 64 else { throw ServingError.invalid("Invalid function tools.") }
        var names = Set<String>()
        for tool in tools {
            try keys(tool, ["type", "function"])
            guard tool["type"] as? String == "function", let function = tool["function"] as? [String: Any] else {
                throw ServingError.invalid("Only function tool declarations are supported.")
            }
            try keys(function, ["name", "description", "parameters", "strict"])
            guard names.insert(try identifier(function["name"])).inserted else { throw ServingError.invalid("Duplicate function tool name.") }
            if let description = function["description"] {
                guard let description = description as? String, description.utf8.count <= 8192 else { throw ServingError.invalid("Invalid function description.") }
            }
            if let strict = function["strict"] { _ = try bool(strict) }
            if let parameters = function["parameters"] { try schema(parameters) }
        }
        return names
    }
    static func format(_ value: Any) throws {
        guard let format = value as? [String: Any], let type = format["type"] as? String else { throw ServingError.invalid("Invalid response format.") }
        if ["text", "json_object"].contains(type) { try keys(format, ["type"]); return }
        try keys(format, ["type", "json_schema"])
        guard type == "json_schema", let wrapper = format["json_schema"] as? [String: Any], let schema = wrapper["schema"] else {
            throw ServingError.invalid("Invalid JSON schema response format.")
        }
        try keys(wrapper, ["name", "description", "strict", "schema"])
        _ = try identifier(wrapper["name"])
        if let description = wrapper["description"] {
            guard let description = description as? String, description.utf8.count <= 8192 else { throw ServingError.invalid("Invalid response format description.") }
        }
        if let strict = wrapper["strict"] { _ = try bool(strict) }
        try self.schema(schema)
    }
    static func schema(_ value: Any, depth: Int = 0) throws {
        guard depth <= 32 else { throw ServingError.invalid("JSON schema is too deeply nested.") }
        if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() { return }
        guard let object = value as? [String: Any], object.count <= 256 else { throw ServingError.invalid("Invalid JSON schema.") }
        try keys(object, ["type", "properties", "required", "additionalProperties", "$defs", "definitions", "$ref",
                          "items", "prefixItems", "anyOf", "oneOf", "allOf", "not", "if", "then", "else",
                          "enum", "const", "title", "description", "default", "examples", "format", "pattern",
                          "minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum", "multipleOf",
                          "minLength", "maxLength", "minItems", "maxItems", "uniqueItems", "minProperties", "maxProperties"])
        if let ref = object["$ref"] {
            guard let ref = ref as? String, ref == "#" || ref.hasPrefix("#/"), ref.utf8.count <= 1024 else {
                throw ServingError.invalid("Only local JSON schema references are supported.")
            }
        }
        for key in ["properties", "$defs", "definitions"] {
            if let child = object[key] {
                guard let children = child as? [String: Any], children.count <= 256 else { throw ServingError.invalid("Invalid JSON schema properties.") }
                for nested in children.values { try schema(nested, depth: depth + 1) }
            }
        }
        for key in ["additionalProperties", "items", "not", "if", "then", "else"] {
            if let nested = object[key] { try schema(nested, depth: depth + 1) }
        }
        for key in ["prefixItems", "anyOf", "oneOf", "allOf"] {
            if let nested = object[key] {
                guard let children = nested as? [Any], !children.isEmpty, children.count <= 128 else { throw ServingError.invalid("Invalid JSON schema alternatives.") }
                for child in children { try schema(child, depth: depth + 1) }
            }
        }
        if let required = object["required"] {
            guard let required = required as? [String], required.count <= 256, Set(required).count == required.count else {
                throw ServingError.invalid("Invalid required JSON schema properties.")
            }
        }
        for key in ["title", "description", "format", "pattern"] {
            if let value = object[key] { guard value is String else { throw ServingError.invalid("Invalid JSON schema annotation.") } }
        }
        for key in ["minLength", "maxLength", "minItems", "maxItems", "minProperties", "maxProperties"] {
            if let value = object[key] { _ = try integer(value, range: 0...1_048_576) }
        }
        for key in ["minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum", "multipleOf"] {
            if let value = object[key] {
                guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite,
                      key != "multipleOf" || number.doubleValue > 0 else { throw ServingError.invalid("Invalid JSON schema numeric bound.") }
            }
        }
        if let value = object["uniqueItems"] { _ = try bool(value) }
        if let value = object["enum"] {
            guard let values = value as? [Any], !values.isEmpty, values.count <= 256 else { throw ServingError.invalid("Invalid JSON schema enum.") }
        }
        if let value = object["examples"] {
            guard let values = value as? [Any], values.count <= 128 else { throw ServingError.invalid("Invalid JSON schema examples.") }
        }
        if let type = object["type"] {
            let types = (type as? String).map { [$0] } ?? (type as? [String] ?? [])
            guard !types.isEmpty, types.allSatisfy({ ["object", "array", "string", "number", "integer", "boolean", "null"].contains($0) }) else {
                throw ServingError.invalid("Invalid JSON schema type.")
            }
        }
    }
}

private struct ServingChatURLTransport: BenchmarkStreamTransport {
    func stream(_ request: URLRequest, maximumResponseBytes: Int,
                receive: @escaping @Sendable (BenchmarkStreamEvent) async throws -> Void) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.connectionProxyDictionary = [:]
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 120
        configuration.timeoutIntervalForResource = 300
        let session = URLSession(configuration: configuration, delegate: RuntimeHTTPPolicy(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        try await withTaskCancellationHandler {
            let (bytes, response) = try await session.bytes(for: request)
            guard let response = response as? HTTPURLResponse, response.expectedContentLength <= Int64(maximumResponseBytes) else {
                throw ServingError.upstream
            }
            try await receive(.response(response))
            var count = 0
            var chunk = Data()
            chunk.reserveCapacity(16_384)
            for try await byte in bytes {
                try Task.checkCancellation()
                guard count < maximumResponseBytes else { throw ServingError.upstream }
                count += 1
                chunk.append(byte)
                if byte == 10 || chunk.count == 16_384 {
                    try await receive(.bytes(chunk))
                    chunk.removeAll(keepingCapacity: true)
                }
            }
            if !chunk.isEmpty { try await receive(.bytes(chunk)) }
            try Task.checkCancellation()
        } onCancel: { session.invalidateAndCancel() }
    }
}

private actor ServingChatResponse {
    private let model: String
    private let identities: Set<String>
    private let streaming: Bool
    private let maxTokens: Int
    private let includeUsage: Bool
    private let start: UInt64
    private let now: @Sendable () -> UInt64
    private let progress: (@Sendable (Double) async -> Void)?
    private var completionTokens: Int?
    private var decoderTokens: Int?
    private var decoderMS: Double?
    private var invalidDecoder = false
    private var conflictingMetrics = false
    private let output: ServingOutput
    private let url: URL
    private let id = "chatcmpl-" + UUID().uuidString.lowercased()
    private let created = Int(Date().timeIntervalSince1970)
    private var responseSeen = false
    private var rejected = false
    private var total = 0
    private var data = Data()
    private var line = Data()
    private var previousCR = false
    private var firstLine = true
    private var event = Data()
    private var sawData = false
    private var done = false
    private var finished = false
    private var sawChoice = false
    private let recordLimit = 1024 * 1024

    init(model: String, modelID: String, profile: RuntimeProfile, streaming: Bool, maxTokens: Int,
         includeUsage: Bool, start: UInt64, now: @escaping @Sendable () -> UInt64,
         progress: (@Sendable (Double) async -> Void)?, output: @escaping ServingOutput) {
        self.model = model
        var identities: Set<String> = [modelID]
        if profile.engine == .mlx, let path = profile.model {
            identities.insert(path)
            identities.insert(URL(fileURLWithPath: path).lastPathComponent)
        }
        self.identities = identities
        self.streaming = streaming
        self.maxTokens = maxTokens
        self.includeUsage = includeUsage
        self.start = start
        self.now = now
        self.progress = progress
        self.output = output
        url = profile.endpoint.appendingPathComponent("v1/chat/completions")
    }
    func receive(_ event: BenchmarkStreamEvent) async throws {
        try Task.checkCancellation()
        switch event {
        case .response(let response):
            guard !responseSeen, response.url == url else { throw ServingError.upstream }
            if [400, 413, 422].contains(response.statusCode) {
                rejected = true
                responseSeen = true
                return
            }
            guard response.statusCode == 200,
                  response.expectedContentLength <= Int64(ServingChat.maximumResponseBytes),
                  response.mimeType?.lowercased() == (streaming ? "text/event-stream" : "application/json") else { throw ServingError.upstream }
            responseSeen = true
        case .bytes(let bytes):
            guard responseSeen, bytes.count <= ServingChat.maximumResponseBytes - total else { throw ServingError.upstream }
            total += bytes.count
            if rejected {
                guard total <= 64 * 1024 else { throw ServingError.upstream }
                data.append(bytes)
                return
            }
            if !streaming { data.append(bytes); return }
            for byte in bytes {
                if previousCR {
                    previousCR = false
                    if byte == 10 { continue }
                }
                if byte == 13 {
                    try await consumeLine()
                    previousCR = true
                } else if byte == 10 {
                    try await consumeLine()
                } else {
                    guard line.count < recordLimit else { throw ServingError.upstream }
                    line.append(byte)
                }
            }
        }
    }
    private func consumeLine() async throws {
        if line.last == 13 { line.removeLast() }
        defer { line.removeAll(keepingCapacity: true) }
        guard var text = String(data: line, encoding: .utf8) else { throw ServingError.upstream }
        if firstLine {
            firstLine = false
            if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        }
        if text.isEmpty {
            if sawData { try await consumeEvent() }
            return
        }
        if text.hasPrefix(":") { return }
        guard !done else { throw ServingError.upstream }
        let split = text.firstIndex(of: ":")
        let field = split.map { String(text[..<$0]) } ?? text
        var value = split.map { String(text[text.index(after: $0)...]) } ?? ""
        if value.hasPrefix(" ") { value.removeFirst() }
        if field == "data" {
            if sawData { event.append(10) }
            guard value.utf8.count <= recordLimit - event.count else { throw ServingError.upstream }
            event.append(contentsOf: value.utf8)
            sawData = true
        } else if field == "event" {
            guard ["message", ""].contains(value) else { throw ServingError.upstream }
        } else if !["id", "retry"].contains(field) { throw ServingError.upstream }
    }
    private func consumeEvent() async throws {
        defer { event.removeAll(keepingCapacity: true); sawData = false }
        guard !done else { throw ServingError.upstream }
        if event == Data("[DONE]".utf8) {
            guard sawChoice, finished else { throw ServingError.upstream }
            done = true
            return
        }
        guard let clean = try sanitize(event, chunk: true) else { return }
        var frame = Data("data: ".utf8)
        frame.append(clean)
        frame.append(contentsOf: [10, 10])
        try await output(200, "text/event-stream", frame)
    }
    func finish() async throws {
        try Task.checkCancellation()
        let end = now()
        guard responseSeen else { throw ServingError.upstream }
        if rejected {
            // Recognize overflow for client compaction without reflecting an
            // engine's private prompt, diagnostics or checkpoint paths.
            let detail = String(decoding: data, as: UTF8.self).lowercased()
            if ["context_length_exceeded", "context length", "exceeds the available context",
                "exceed_context_size", "prompt is too long", "context window"].contains(where: detail.contains) {
                throw ServingError.invalidContext
            }
            throw ServingError.upstream
        }
        if streaming {
            // EOF is not an implicit event delimiter or successful completion.
            guard done, line.isEmpty, !sawData else { throw ServingError.upstream }
            try await output(200, "text/event-stream", Data("data: [DONE]\n\n".utf8))
        } else {
            guard let clean = try sanitize(data, chunk: false) else { throw ServingError.upstream }
            try await output(200, "application/json", clean)
        }
        try Task.checkCancellation()
        if let progress, let rate = outputRate(end: end) { await progress(rate) }
    }
    private func sanitize(_ data: Data, chunk: Bool) throws -> Data? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], object["error"] == nil,
              let identity = object["model"] as? String, identities.contains(identity),
              let choices = object["choices"] as? [[String: Any]], choices.count <= 1,
              chunk || choices.count == 1 else { throw ServingError.upstream }
        var clean: [String: Any] = ["id": id, "object": chunk ? "chat.completion.chunk" : "chat.completion", "created": created, "model": model]
        var cleanChoices: [[String: Any]] = []
        for choice in choices {
            guard try ChatInput.integer(choice["index"] ?? NSNull(), range: 0...0) == 0 else { throw ServingError.upstream }
            let finish = choice["finish_reason"] as? String
            guard choice["finish_reason"] == nil || choice["finish_reason"] is NSNull || finish != nil,
                  finish == nil || ["stop", "length", "tool_calls", "content_filter"].contains(finish!),
                  !finished else { throw ServingError.upstream }
            let key = chunk ? "delta" : "message"
            guard let message = choice[key] as? [String: Any] else { throw ServingError.upstream }
            var cleanMessage: [String: Any] = [:]
            if let role = message["role"] { guard role as? String == "assistant" else { throw ServingError.upstream }; cleanMessage["role"] = "assistant" }
            if !chunk { cleanMessage["role"] = "assistant" }
            for key in ["content", "reasoning_content", "reasoning", "refusal"] {
                if let value = message[key] {
                    guard value is String || value is NSNull else { throw ServingError.upstream }
                    cleanMessage[key] = value
                }
            }
            if let calls = message["tool_calls"], !(calls is NSNull) {
                guard let calls = calls as? [[String: Any]], calls.count <= 16 else { throw ServingError.upstream }
                var cleanCalls: [[String: Any]] = []
                for call in calls {
                    var cleanCall: [String: Any] = [:]
                    if chunk { cleanCall["index"] = try ChatInput.integer(call["index"] ?? NSNull(), range: 0...15) }
                    if let id = call["id"] { cleanCall["id"] = try ChatInput.identifier(id, maximum: 128) }
                    else if !chunk { throw ServingError.upstream }
                    if let type = call["type"] { guard type as? String == "function" else { throw ServingError.upstream }; cleanCall["type"] = "function" }
                    else if !chunk { throw ServingError.upstream }
                    if let function = call["function"] {
                        guard let function = function as? [String: Any] else { throw ServingError.upstream }
                        var cleanFunction: [String: Any] = [:]
                        if let name = function["name"] {
                            if chunk, let name = name as? String, name.isEmpty { cleanFunction["name"] = "" }
                            else { cleanFunction["name"] = try ChatInput.identifier(name) }
                        } else if !chunk { throw ServingError.upstream }
                        if let arguments = function["arguments"] { guard arguments is String else { throw ServingError.upstream }; cleanFunction["arguments"] = arguments }
                        else if !chunk { throw ServingError.upstream }
                        cleanCall["function"] = cleanFunction
                    } else if !chunk { throw ServingError.upstream }
                    cleanCalls.append(cleanCall)
                }
                cleanMessage["tool_calls"] = cleanCalls
            }
            if !chunk { guard finish != nil, cleanMessage["content"] != nil || cleanMessage["tool_calls"] != nil || cleanMessage["refusal"] != nil else { throw ServingError.upstream } }
            cleanChoices.append(["index": 0, key: cleanMessage, "finish_reason": finish.map { $0 as Any } ?? NSNull()])
            sawChoice = true
            if finish != nil { finished = true }
        }
        clean["choices"] = cleanChoices
        var outputTokens: Int?
        if let usage = object["usage"], !(usage is NSNull) {
            guard let usage = usage as? [String: Any] else { throw ServingError.upstream }
            var cleanUsage: [String: Any] = [:]
            for key in ["prompt_tokens", "completion_tokens", "total_tokens"] {
                if let value = usage[key] { cleanUsage[key] = try ChatInput.integer(value, range: 0...(key == "completion_tokens" ? maxTokens : 2_097_152)) }
            }
            if let details = usage["prompt_tokens_details"] as? [String: Any], let cached = details["cached_tokens"] {
                let count = try ChatInput.integer(cached, range: 0...1_048_576)
                guard let prompt = cleanUsage["prompt_tokens"] as? Int, count <= prompt else { throw ServingError.upstream }
                cleanUsage["prompt_tokens_details"] = ["cached_tokens": count]
            }
            outputTokens = cleanUsage["completion_tokens"] as? Int
            if !chunk || includeUsage { clean["usage"] = cleanUsage }
        }
        // Only terminal totals are meaningful; never estimate tokens from
        // content, reasoning text, tool arguments, or the number of SSE deltas.
        if finished { recordMetrics(object, completion: outputTokens) }
        if chunk, cleanChoices.isEmpty, clean["usage"] == nil { return nil }
        return try JSONSerialization.data(withJSONObject: clean, options: [.sortedKeys])
    }

    private func recordMetrics(_ object: [String: Any], completion: Int?) {
        if let completion {
            if let previous = completionTokens, previous != completion { conflictingMetrics = true }
            completionTokens = completion
        }
        if let raw = object["timings"], !(raw is NSNull) {
            guard let timings = raw as? [String: Any] else { invalidDecoder = true; return }
            if let rawCount = timings["predicted_n"] {
                if let count = try? ChatInput.integer(rawCount, range: 0...maxTokens) {
                    if let previous = decoderTokens, previous != count { conflictingMetrics = true }
                    decoderTokens = count
                } else { invalidDecoder = true }
            }
            if let rawMS = timings["predicted_ms"] {
                // Sub-millisecond samples do not establish a stable rate.
                if let number = rawMS as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                   number.doubleValue.isFinite, (1...300_000).contains(number.doubleValue) {
                    if let previous = decoderMS, previous != number.doubleValue { invalidDecoder = true }
                    decoderMS = number.doubleValue
                } else { invalidDecoder = true }
            }
        }
    }

    // One final per-turn sample, only after the complete reply has validated
    // and relayed successfully. Decoder time excludes prefill; the fallback
    // includes the entire upstream request (and streaming backpressure).
    private func outputRate(end: UInt64) -> Double? {
        guard !conflictingMetrics else { return nil }
        if let completionTokens, let decoderTokens, completionTokens != decoderTokens { return nil }
        if !invalidDecoder, let milliseconds = decoderMS, let count = decoderTokens ?? completionTokens,
           count > 0 {
            let rate = Double(count) * 1000 / milliseconds
            if rate.isFinite, rate > 0 { return rate }
        }
        guard let count = completionTokens, count > 0, end > start else { return nil }
        let seconds = Double(end - start) / 1_000_000_000
        guard seconds >= 0.001 else { return nil }
        let rate = Double(count) / seconds
        return rate.isFinite && rate > 0 ? rate : nil
    }
}

import Foundation

private struct ServingChatCheckFailure: Error { let message: String }

private final class ServingChatFixtureClock: @unchecked Sendable {
    private let lock = NSLock()
    private var first = true
    private let end: UInt64
    init(end: UInt64 = 3_000_000_000) { self.end = end }
    func now() -> UInt64 {
        lock.lock()
        defer { first = false; lock.unlock() }
        return first ? 1_000_000_000 : end
    }
}

private actor ServingChatOutputCapture {
    private var values: [(Int, String, Data)] = []
    private var speeds: [Double] = []
    func appendSpeed(_ value: Double) { speeds.append(value) }
    func speedSnapshot() -> [Double] { speeds }
    func append(_ status: Int, _ mime: String, _ body: Data) { values.append((status, mime, body)) }
    func snapshot() -> [(Int, String, Data)] { values }
}

private struct ServingChatFixture: BenchmarkStreamTransport {
    let chunks: [Data]
    var status = 200
    var mime = "application/json"
    var responseURL: URL? = nil
    var contentLength: Int? = nil
    var failure = false
    var beforeChunk: (@Sendable (Int) async throws -> Void)? = nil

    func stream(_ request: URLRequest, maximumResponseBytes: Int,
                receive: @escaping @Sendable (BenchmarkStreamEvent) async throws -> Void) async throws {
        var headers = ["Content-Type": mime]
        if let contentLength { headers["Content-Length"] = String(contentLength) }
        let response = HTTPURLResponse(url: responseURL ?? request.url!, statusCode: status,
                                       httpVersion: "HTTP/1.1", headerFields: headers)!
        try await receive(.response(response))
        for (index, chunk) in chunks.enumerated() {
            try await beforeChunk?(index)
            try await receive(.bytes(chunk))
        }
        if failure { throw ServingChatCheckFailure(message: "private/path prompt contents upstream engine error") }
    }
}

private actor ServingChatIdleFixture: BenchmarkStreamTransport {
    private var started = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var cancelled = false
    func stream(_ request: URLRequest, maximumResponseBytes: Int,
                receive: @escaping @Sendable (BenchmarkStreamEvent) async throws -> Void) async throws {
        started = true
        waiter?.resume()
        waiter = nil
        do { try await Task.sleep(nanoseconds: 60_000_000_000) }
        catch { cancelled = true; throw error }
    }
    func waitForStart() async {
        if started { return }
        await withCheckedContinuation { waiter = $0 }
    }
    func wasCancelled() -> Bool { cancelled }
}

enum ServingChatChecks {
    private static let profile = RuntimeProfile(id: "private-launch", engine: .mlx,
                                               endpoint: URL(string: "http://127.0.0.1:18473")!,
                                               model: "/private/model/location/weights", context: 8192)
    private static var request: [String: Any] { ["model": "local", "messages": [["role": "user", "content": "Hi"]]] }

    static func run() async throws {
        try clientValidation()
        try toolAndSchemaTranscripts()
        try await agentCompaction()
        try await selectedBudgetAndOrigin()
        try await privateIdentityAndResponseFiltering()
        try await incrementalUnicodeAndTools()
        try await outputTokenMetrics()
        try await malformedUpstreams()
        try await cancellation()
    }
    private static func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw ServingChatCheckFailure(message: message) }
    }
    private static func encoded(_ value: Any) throws -> Data { try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) }
    private static func invalid(_ body: [String: Any]) throws {
        do { _ = try ServingChat(encoded(body)) }
        catch ServingError.invalid { return }
        throw ServingChatCheckFailure(message: "Unsafe or malformed client input was accepted")
    }
    private static func clientValidation() throws {
        let overrides: [(String, Any)] = [
            ("stream", 1), ("max_tokens", true), ("max_tokens", 2049), ("max_tokens", 1.5),
            ("temperature", 0.7), ("temperature", false), ("reasoning_effort", "high"), ("cache_salt", "other-client"),
            ("chat_template_kwargs", ["enable_thinking": true]), ("options", ["num_ctx": 1024]),
            ("api_key", "secret"), ("base_url", "https://example.invalid"), ("n", 2)
        ]
        for (key, value) in overrides {
            var body = request
            body[key] = value
            try invalid(body)
        }
        let media: [[String: Any]] = [
            ["type": "image_url", "image_url": ["url": "http://example.invalid/image"]],
            ["type": "input_audio", "input_audio": ["data": "AAAA", "format": "wav"]],
            ["type": "text", "text": "Hi", "url": "https://example.invalid"]
        ]
        for block in media {
            var body = request
            body["messages"] = [["role": "user", "content": [block]]]
            try invalid(body)
        }
        var body = request
        body["temperature"] = 0
        _ = try ServingChat(encoded(body))
        body["messages"] = [["role": "user", "content": [["type": "text", "text": "one"], ["type": "text", "text": "two"]]]]
        _ = try ServingChat(encoded(body))
        body["messages"] = [["role": "assistant", "content": "Earlier reply", "tool_calls": NSNull()], ["role": "user", "content": "Continue"]]
        _ = try ServingChat(encoded(body))
        do { _ = try ServingChat(Data(repeating: 32, count: ServingChat.maximumRequestBytes + 1)) }
        catch ServingError.invalid { return }
        throw ServingChatCheckFailure(message: "Unbounded request was accepted")
    }
    private static func toolAndSchemaTranscripts() throws {
        let call: [String: Any] = ["id": "call_1", "type": "function", "function": ["name": "read_file", "arguments": "{\"path\":\"main.swift\"}"]]
        let schema: [String: Any] = ["type": "object", "properties": ["path": ["$ref": "#/$defs/path"]],
                                     "$defs": ["path": ["type": "string"]], "required": ["path"], "additionalProperties": false]
        var body = request
        body["tools"] = [["type": "function", "function": ["name": "read_file", "parameters": schema, "strict": true]]]
        body["tool_choice"] = ["type": "function", "function": ["name": "read_file"]]
        body["response_format"] = ["type": "json_schema", "json_schema": ["name": "result", "strict": true, "schema": schema]]
        body["messages"] = [["role": "user", "content": "Read main.swift"],
                            ["role": "assistant", "content": NSNull(), "tool_calls": [call]],
                            ["role": "tool", "tool_call_id": "call_1", "content": "print(1)"]]
        _ = try ServingChat(encoded(body))
        var bad = body
        bad["messages"] = [["role": "assistant", "content": NSNull(), "tool_calls": [call]]]
        try invalid(bad)
        bad["messages"] = [["role": "tool", "tool_call_id": "unknown", "content": "untrusted result"]]
        try invalid(bad)
        bad = body
        bad["tools"] = [["type": "function", "function": ["name": "read_file", "description": ["not": "text"]]]]
        try invalid(bad)
        bad = body
        bad["tools"] = [["type": "web_search", "url": "https://example.invalid"]]
        try invalid(bad)
        bad = body
        bad["response_format"] = ["type": "json_schema", "json_schema": ["name": "result", "schema": ["$ref": "https://example.invalid/schema"]]]
        try invalid(bad)
        bad = body
        bad["response_format"] = ["type": "json_schema", "json_schema": ["name": "result", "schema": ["type": "string", "minLength": "invalid"]]]
        try invalid(bad)
        bad = body
        bad["tool_choice"] = ["type": "function", "function": ["name": "undeclared"]]
        try invalid(bad)
        var nested: [String: Any] = ["type": "string"]
        for _ in 0..<34 { nested = ["type": "array", "items": nested] }
        bad["response_format"] = ["type": "json_schema", "json_schema": ["name": "result", "schema": nested]]
        try invalid(bad)
    }
    private static func agentCompaction() async throws {
        var body = request
        body["chat_template_kwargs"] = ["preserve_thinking": true]
        body["reasoning_effort"] = "minimal"
        let disabled = try ServingChat(encoded(body), agent: true)
        try require(disabled.thinking == .off, "OMP off was interpreted as forced thinking")
        var override = body
        override["chat_template_kwargs"] = ["preserve_thinking": true, "enable_thinking": true]
        do {
            _ = try ServingChat(encoded(override), agent: true)
            throw ServingChatCheckFailure(message: "Agent could override the local launch template")
        } catch ServingError.invalid { }
        body["reasoning_effort"] = "medium"
        body["max_completion_tokens"] = 8192
        body["messages"] = [["role": "assistant", "reasoning_content": "private", "content": "Done"],
                            ["role": "user", "content": "Summarize"]]
        try invalid(body)
        let fixture = ServingChatFixture(chunks: [Data("context length exceeded: /private/model".utf8)], status: 400)
        let chat = try ServingChat(encoded(body), transport: fixture, agent: true)
        let settings = BenchmarkSuite.Settings(maxTokens: 2048, thinking: chat.thinking)
        let upstream = try chat.request(profile: profile, modelID: "default_model", settings: settings)
        let sent = try JSONSerialization.jsonObject(with: upstream.httpBody!) as! [String: Any]
        let messages = sent["messages"] as! [[String: Any]]
        try require(sent["max_tokens"] as? Int == 2048 && sent["reasoning_effort"] as? String == "low"
                    && messages[0]["reasoning_content"] == nil && messages[0]["content"] as? String == "Done",
                    "Agent summary exceeded the launch budget or replayed reasoning")
        do {
            try await chat.send(profile: profile, modelID: "default_model", settings: settings) { _, _, _ in
                throw ServingChatCheckFailure(message: "Engine error forwarded to client")
            }
            throw ServingChatCheckFailure(message: "Failed to signal context overflow")
        } catch ServingError.invalid(let reason) {
            try require(reason.contains("context length") && !reason.contains("private"), "Unsafe overflow response")
        }
    }
    private static func upstream(_ action: () async throws -> Void) async throws {
        do { try await action() }
        catch ServingError.upstream { return }
        throw ServingChatCheckFailure(message: "Expected a sanitized upstream failure")
    }
    private static func selectedBudgetAndOrigin() async throws {
        var body = request
        body["max_tokens"] = 513
        let chat = try ServingChat(encoded(body), transport: ServingChatFixture(chunks: []))
        do {
            try await chat.send(profile: profile, modelID: "default_model", settings: .init()) { _, _, _ in }
            throw ServingChatCheckFailure(message: "Client escaped the measured output budget")
        } catch ServingError.invalid { }
        var blocked = profile
        blocked = RuntimeProfile(id: blocked.id, engine: .mlx, endpoint: URL(string: "http://localhost:18473")!, context: 8192)
        let unsafe = blocked
        try await upstream {
            try await chat.send(profile: unsafe, modelID: "default_model", settings: .init()) { _, _, _ in }
        }
    }
    private static func completion(_ identity: String) -> [String: Any] {
        ["model": identity, "id": "/private/model/location", "object": "chat.completion", "created": 1,
         "choices": [["index": 0, "message": ["role": "assistant", "content": "Hello", "private_path": "/private/model/location"], "finish_reason": "stop"]],
         "usage": ["prompt_tokens": 9, "completion_tokens": 1, "total_tokens": 10], "engine_error": "private engine diagnostics"]
    }
    private static func privateIdentityAndResponseFiltering() async throws {
        for identity in ["default_model", profile.model!, "weights"] {
            let capture = ServingChatOutputCapture()
            let chat = try ServingChat(encoded(request), transport: ServingChatFixture(chunks: [try encoded(completion(identity))]))
            try await chat.send(profile: profile, modelID: "default_model", settings: .init()) { status, mime, data in
                await capture.append(status, mime, data)
            }
            let values = await capture.snapshot()
            try require(values.count == 1 && values[0].0 == 200 && values[0].1 == "application/json", "Nonstream reply was not atomic JSON")
            let text = String(decoding: values[0].2, as: UTF8.self)
            let reply = try JSONSerialization.jsonObject(with: values[0].2) as! [String: Any]
            try require(reply["model"] as? String == "local" && !text.contains("private") && !text.contains("weights") && !text.contains("diagnostics"), "Response leaked launch identity or diagnostics")
        }
    }
    private static func frame(_ object: [String: Any]) throws -> Data {
        var data = Data("data: ".utf8)
        data.append(try encoded(object))
        data.append(Data("\r\n\r\n".utf8))
        return data
    }
    private static func incrementalUnicodeAndTools() async throws {
        let capture = ServingChatOutputCapture()
        let firstJSON = try frame(["model": "default_model", "choices": [["index": 0, "delta": ["role": "assistant", "content": "Hé🙂"], "finish_reason": NSNull()]]])
        let first = Data(("\u{FEFF}" + String(decoding: firstJSON, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\r")).utf8)
        let call = try frame(["model": "default_model", "choices": [["index": 0, "delta": ["tool_calls": [["index": 0, "id": "call_1", "type": "function", "function": ["name": "read_file", "arguments": "{\"path\":"]]]], "finish_reason": NSNull()]]])
        let end = try frame(["model": "default_model", "choices": [["index": 0, "delta": ["tool_calls": [["index": 0, "function": ["arguments": "\"main.swift\"}"]]]], "finish_reason": "tool_calls"]]])
        let usage = try frame(["model": "default_model", "choices": [], "usage": ["prompt_tokens": 9, "completion_tokens": 12, "total_tokens": 21]])
        // Split every UTF-8 byte; the second event must see the first already relayed.
        var chunks = first.map { Data([$0]) }
        chunks += [call, end, usage, Data("data: [DONE]\n\n".utf8)]
        let firstCount = first.count
        let fixture = ServingChatFixture(chunks: chunks, mime: "text/event-stream; charset=utf-8", beforeChunk: { index in
            if index == firstCount {
                let values = await capture.snapshot()
                try require(values.count == 1, "SSE buffered until generation finished")
            }
        })
        var body = request
        body["stream"] = true
        body["stream_options"] = ["include_usage": true]
        let chat = try ServingChat(encoded(body), transport: fixture)
        try await chat.send(profile: profile, modelID: "default_model", settings: .init()) { status, mime, data in
            await capture.append(status, mime, data)
        }
        let values = await capture.snapshot()
        let text = values.map { String(decoding: $0.2, as: UTF8.self) }.joined()
        try require(values.count == 5 && values.allSatisfy({ $0.0 == 200 && $0.1 == "text/event-stream" }) && text.contains("Hé🙂") && text.contains("read_file") && text.hasSuffix("data: [DONE]\n\n") && !text.contains("default_model"), "SSE text, tools, usage or stable alias was corrupted")
    }
    private static func outputTokenMetrics() async throws {
        func collect(_ chunks: [Data], stream: Bool = false, includeUsage: Bool = false,
                     end: UInt64 = 3_000_000_000) async throws -> ([Double], [(Int, String, Data)]) {
            let capture = ServingChatOutputCapture()
            let clock = ServingChatFixtureClock(end: end)
            var body = request
            body["stream"] = stream
            if stream { body["stream_options"] = ["include_usage": includeUsage] }
            let chat = try ServingChat(encoded(body),
                                       transport: ServingChatFixture(chunks: chunks, mime: stream ? "text/event-stream" : "application/json"),
                                       now: { clock.now() })
            if stream {
                let upstream = try chat.request(profile: profile, modelID: "default_model", settings: .init())
                let sent = try JSONSerialization.jsonObject(with: upstream.httpBody!) as! [String: Any]
                try require((sent["stream_options"] as? [String: Any])?["include_usage"] as? Bool == true,
                            "Streaming metrics did not request authoritative usage")
            }
            try await chat.send(profile: profile, modelID: "default_model", settings: .init(),
                                progress: { await capture.appendSpeed($0) },
                                output: { await capture.append($0, $1, $2) })
            return await (capture.speedSnapshot(), capture.snapshot())
        }

        let textReply = try await collect([encoded(completion("default_model"))])
        try require(textReply.0 == [0.5], "Text completion throughput did not use authoritative token usage")
        var toolReply = completion("default_model")
        toolReply["choices"] = [["index": 0, "message": ["role": "assistant", "content": NSNull(),
            "tool_calls": [["id": "call_1", "type": "function", "function": ["name": "read_file", "arguments": "{\"path\":\"main.swift\"}"]]]],
            "finish_reason": "tool_calls"]]
        toolReply["usage"] = ["prompt_tokens": 9, "completion_tokens": 12, "total_tokens": 21]
        let fallback = try await collect([encoded(toolReply)])
        try require(fallback.0 == [6], "Tool-only nonstream rate did not use completion tokens over the whole request")
        toolReply["timings"] = ["predicted_n": 12, "predicted_ms": 500]
        let decoded = try await collect([encoded(toolReply)])
        try require(decoded.0 == [24], "Validated decoder timing did not take precedence over request time")
        try require(!String(decoding: decoded.1[0].2, as: UTF8.self).contains("timings"), "Private timing metadata leaked to the client")

        let invalidTimings: [Any] = [0, -1, true, "500", 0.000001, 300_001]
        for invalidMS in invalidTimings {
            toolReply["timings"] = ["predicted_n": 12, "predicted_ms": invalidMS]
            let result = try await collect([encoded(toolReply)])
            try require(result.0 == [6], "Invalid decoder timing prevented a validated usage fallback")
        }
        toolReply["timings"] = ["predicted_n": 11, "predicted_ms": 500]
        let conflict = try await collect([encoded(toolReply)])
        try require(conflict.0.isEmpty, "Contradictory decoder and usage token counts produced a rate")
        toolReply["timings"] = ["predicted_n": 12, "predicted_ms": 500]
        toolReply.removeValue(forKey: "usage")
        let timingOnly = try await collect([encoded(toolReply)])
        try require(timingOnly.0 == [24], "Validated decoder count and time required unrelated usage")
        toolReply["timings"] = ["predicted_per_second": 999_999]
        let unverifiedRate = try await collect([encoded(toolReply)])
        try require(unverifiedRate.0.isEmpty, "An unsupported rate or tool text was treated as measured token throughput")
        toolReply.removeValue(forKey: "timings")
        toolReply["usage"] = ["completion_tokens": 0]
        let zero = try await collect([encoded(toolReply)])
        try require(zero.0.isEmpty, "A zero-output turn published an invalid rate")
        toolReply["usage"] = ["completion_tokens": 12]
        for end in [UInt64(1_000_000_000), 999_999_999, 1_000_000_001] {
            let invalidElapsed = try await collect([encoded(toolReply)], end: end)
            try require(invalidElapsed.0.isEmpty, "A zero, reversed, or sub-millisecond request clock produced a rate")
        }

        let call = try frame(["model": "default_model", "choices": [["index": 0,
            "delta": ["tool_calls": [["index": 0, "id": "call_1", "type": "function",
                                     "function": ["name": "read_file", "arguments": "{\"path\":"]]]],
            "finish_reason": NSNull()]]])
        let terminal = try frame(["model": "default_model", "choices": [["index": 0,
            "delta": ["tool_calls": [["index": 0, "function": ["arguments": "\"main.swift\"}"]]]],
            "finish_reason": "tool_calls"]]])
        let usage = try frame(["model": "default_model", "choices": [], "usage": ["completion_tokens": 12]])
        let done = Data("data: [DONE]\n\n".utf8)
        let streamed = try await collect([call, terminal, usage, done], stream: true)
        let wire = streamed.1.map { String(decoding: $0.2, as: UTF8.self) }.joined()
        try require(streamed.0 == [6] && streamed.1.count == 3 && !wire.contains("usage") && wire.contains("read_file"),
                    "Streaming tool metrics counted deltas or relayed unsolicited usage")
        let fragmented = try await collect((call + terminal + usage + done).map { Data([$0]) }, stream: true)
        try require(fragmented.0 == streamed.0, "Network fragmentation changed the measured output token rate")
        let requested = try await collect([call, terminal, usage, done], stream: true, includeUsage: true)
        try require(requested.0 == [6] && requested.1.count == 4 &&
                    requested.1.contains(where: { String(decoding: $0.2, as: UTF8.self).contains("completion_tokens") }),
                    "An explicit client usage request was not preserved")
        let noUsage = try await collect([call, terminal, done], stream: true)
        try require(noUsage.0.isEmpty, "A tool-call stream without a token count invented a rate")
        let timedUsage = try frame(["model": "default_model", "choices": [], "usage": ["completion_tokens": 12],
                                   "timings": ["predicted_n": 12, "predicted_ms": 500]])
        let streamDecode = try await collect([call, terminal, timedUsage, done], stream: true)
        try require(streamDecode.0 == [24], "Streaming decoder timing was ignored")
        let conflictingUsage = try frame(["model": "default_model", "choices": [], "usage": ["completion_tokens": 13]])
        let conflictingStream = try await collect([call, terminal, usage, conflictingUsage, done], stream: true)
        try require(conflictingStream.0.isEmpty, "Conflicting terminal usage produced a dashboard rate")

        for fixture in [
            ServingChatFixture(chunks: [call, terminal, usage], mime: "text/event-stream"),
            ServingChatFixture(chunks: [try encoded(toolReply)], failure: true)
        ] {
            let capture = ServingChatOutputCapture()
            let clock = ServingChatFixtureClock()
            var body = request
            body["stream"] = fixture.mime == "text/event-stream"
            let chat = try ServingChat(encoded(body), transport: fixture, now: { clock.now() })
            try await upstream {
                try await chat.send(profile: profile, modelID: "default_model", settings: .init(),
                                    progress: { await capture.appendSpeed($0) },
                                    output: { await capture.append($0, $1, $2) })
            }
            let speeds = await capture.speedSnapshot()
            try require(speeds.isEmpty, "A truncated or failed turn published a successful throughput sample")
        }
        let implicit = try ServingChat(encoded(request), agent: true)
        try require(!implicit.requestedThinking, "Missing agent reasoning effort was treated as explicit")
        for effort in ["minimal", "off", "none", "low", "high"] {
            var body = request
            body["reasoning_effort"] = effort
            let explicit = try ServingChat(encoded(body), agent: true)
            try require(explicit.requestedThinking, "Explicit agent reasoning effort was lost")
        }
    }
    private static func malformedUpstreams() async throws {
        var badBudget = completion("default_model")
        badBudget["usage"] = ["prompt_tokens": 10, "completion_tokens": 513]
        let fixtures: [ServingChatFixture] = [
            ServingChatFixture(chunks: [try encoded(completion("/unrelated/private/model"))]),
            ServingChatFixture(chunks: [try encoded(badBudget)]),
            ServingChatFixture(chunks: [Data("{\"error\":\"private engine error\"}".utf8)]),
            ServingChatFixture(chunks: [], status: 302, responseURL: URL(string: "http://example.invalid/redirect")),
            ServingChatFixture(chunks: [], contentLength: ServingChat.maximumResponseBytes + 1),
            ServingChatFixture(chunks: [Data(repeating: 32, count: ServingChat.maximumResponseBytes + 1)]),
            ServingChatFixture(chunks: [], failure: true)
        ]
        for fixture in fixtures {
            let capture = ServingChatOutputCapture()
            let chat = try ServingChat(encoded(request), transport: fixture)
            try await upstream { try await chat.send(profile: profile, modelID: "default_model", settings: .init()) { status, mime, data in await capture.append(status, mime, data) } }
            let values = await capture.snapshot()
            try require(values.isEmpty, "Invalid nonstream upstream leaked a response")
        }
        let valid = try frame(["model": "default_model", "choices": [["index": 0, "delta": ["content": "partial"], "finish_reason": NSNull()]]])
        let terminal = try frame(["model": "default_model", "choices": [["index": 0, "delta": [:], "finish_reason": "stop"]]])
        for data in [valid, valid + Data("data: [DONE]\n\n".utf8), terminal + Data("data: [DONE]".utf8), terminal + Data("data: [DONE]\n\ndata: {}\n\n".utf8), Data("event: error\ndata: {\"error\":\"private\"}\n\n".utf8)] {
            var body = request
            body["stream"] = true
            let capture = ServingChatOutputCapture()
            let chat = try ServingChat(encoded(body), transport: ServingChatFixture(chunks: [data], mime: "text/event-stream"))
            try await upstream { try await chat.send(profile: profile, modelID: "default_model", settings: .init()) { status, mime, data in await capture.append(status, mime, data) } }
            let values = await capture.snapshot()
            try require(!values.contains(where: { String(decoding: $0.2, as: UTF8.self).contains("[DONE]") }), "Truncated or malformed stream claimed completion")
        }
    }
    private static func cancellation() async throws {
        let fixture = ServingChatIdleFixture()
        let chat = try ServingChat(encoded(request), transport: fixture)
        let task = Task { try await chat.send(profile: profile, modelID: "default_model", settings: .init()) { _, _, _ in } }
        await fixture.waitForStart()
        task.cancel()
        do { try await task.value; throw ServingChatCheckFailure(message: "Cancellation unexpectedly succeeded") }
        catch is CancellationError { }
        let cancelled = await fixture.wasCancelled()
        try require(cancelled, "Cancellation did not interrupt the idle upstream")
    }
}

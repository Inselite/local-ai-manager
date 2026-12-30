import Foundation

private struct BenchmarkStreamCheckFailure: Error { let message: String }

private final class BenchmarkFixtureClock: @unchecked Sendable {
    private let lock = NSLock()
    private var tick: UInt64 = 995_000_000
    func now() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        tick += 5_000_000
        return tick
    }
}

private actor BenchmarkFixtureStream: BenchmarkStreamTransport {
    let chunks: [Data]
    let status: Int
    let mime: String
    let responseURL: URL?
    let contentLength: Int?
    let abort: Bool
    private var requests: [URLRequest] = []

    init(_ chunks: [Data], native: Bool = false, status: Int = 200, mime: String? = nil,
         responseURL: URL? = nil, contentLength: Int? = nil, abort: Bool = false) {
        self.chunks = chunks
        self.status = status
        self.mime = mime ?? (native ? "application/x-ndjson" : "text/event-stream; charset=utf-8")
        self.responseURL = responseURL
        self.contentLength = contentLength
        self.abort = abort
    }

    func stream(_ request: URLRequest, maximumResponseBytes: Int,
                receive: @escaping @Sendable (BenchmarkStreamEvent) async throws -> Void) async throws {
        requests.append(request)
        guard maximumResponseBytes == BenchmarkStream.maximumResponseBytes,
              request.httpMethod == "POST", request.httpShouldHandleCookies == false,
              request.value(forHTTPHeaderField: "Authorization") == nil,
              request.value(forHTTPHeaderField: "Cookie") == nil,
              request.timeoutInterval > 0, request.timeoutInterval <= 120 else {
            throw BenchmarkStreamCheckFailure(message: "Unsafe benchmark HTTP policy")
        }
        var headers = ["Content-Type": mime]
        if let contentLength { headers["Content-Length"] = String(contentLength) }
        let response = HTTPURLResponse(url: responseURL ?? request.url!, statusCode: status,
                                       httpVersion: "HTTP/1.1", headerFields: headers)!
        try await receive(.response(response))
        for chunk in chunks { try await receive(.bytes(chunk)) }
        if abort { throw BenchmarkStreamCheckFailure(message: "private model path and generated text") }
    }

    func recorded() -> [URLRequest] { requests }
}

private actor BenchmarkCancellationStream: BenchmarkStreamTransport {
    private var started = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var interrupted = false

    func stream(_ request: URLRequest, maximumResponseBytes: Int,
                receive: @escaping @Sendable (BenchmarkStreamEvent) async throws -> Void) async throws {
        started = true
        waiter?.resume()
        waiter = nil
        do { try await Task.sleep(nanoseconds: 60_000_000_000) }
        catch { interrupted = true; throw error }
        throw BenchmarkStreamCheckFailure(message: "Benchmark cancellation did not interrupt transport")
    }

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { waiter = $0 }
    }
    func wasInterrupted() -> Bool { interrupted }
}

enum BenchmarkStreamChecks {
    private static let nativeText = #"{"response":"hello","done":false}"# + "\n"
    private static let nativeEnd = #"{"response":"","done":true,"done_reason":"stop","prompt_eval_count":9,"eval_count":2,"load_duration":1000000,"prompt_eval_duration":2000000,"eval_duration":3000000}"# + "\n"
    private static let sseText = #"data: {"choices":[{"index":0,"text":"hello","finish_reason":null}]}"# + "\n\n"
    private static let sseEnd = #"data: {"choices":[{"index":0,"text":"","finish_reason":"length"}]}"# + "\n\n"
    private static let sseDone = "data: [DONE]\n\n"

    static func run() async throws {
        try await exactRequestsAndNativeMetrics()
        try await incrementalSSEAndTTFT()
        try await authoritativeCountsOnly()
        try await malformedStreamsFailClosed()
        try await invalidRequestsNeverSend()
        try await boundedResponsesAndHTTPPolicy()
        try await cancellationDisconnects()
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw BenchmarkStreamCheckFailure(message: message) }
    }

    private static func request(_ engine: RuntimeID = .ollama, port: Int = 18473,
                                model: String = "exact/model", prompt: String = "<raw>\nQuestion\nAnswer:",
                                context: Int = 2048, maxTokens: Int = 96) -> BenchmarkRequest {
        BenchmarkRequest(engine: engine, port: port, model: model, prompt: prompt, context: context, maxTokens: maxTokens)
    }

    private static func reject(_ action: () async throws -> Void) async throws {
        do { try await action() }
        catch let error as RuntimeError {
            try require(!error.message.contains("private") && !error.message.contains("hello"), "Benchmark error leaked server content")
            return
        }
        throw BenchmarkStreamCheckFailure(message: "Expected a sanitized benchmark failure")
    }

    private static func exactRequestsAndNativeMetrics() async throws {
        let fixture = BenchmarkFixtureStream([Data((nativeText + nativeEnd).utf8)], native: true)
        let clock = BenchmarkFixtureClock()
        let result = try await BenchmarkStream(transport: fixture, now: { clock.now() }).generate(request())
        try require(result.text == "hello" && result.promptTokens == 9 && result.generatedTokens == 2,
                    "Native text or authoritative token counts changed")
        try require(result.serverLoadMS == 1 && result.serverPrefillMS == 2 && result.serverDecodeMS == 3,
                    "Native nanosecond timings were not converted to milliseconds")
        try require(result.firstTokenMS == 5 && result.elapsedMS == 10 && result.finishReason == "stop",
                    "Native TTFT or monotonic elapsed time was not preserved")
        let recorded = await fixture.recorded()
        let http = recorded[0]
        let body = try JSONSerialization.jsonObject(with: http.httpBody!) as! [String: Any]
        let options = body["options"] as! [String: Any]
        try require(http.url?.absoluteString == "http://127.0.0.1:18473/api/generate" && recorded.count == 1,
                    "Native generation reached an unexpected endpoint")
        try require(body["prompt"] as? String == request().prompt && body["model"] as? String == "exact/model" &&
                    body["raw"] as? Bool == true && body["stream"] as? Bool == true && body["keep_alive"] as? String == "5m" &&
                    options["num_ctx"] as? Int == 2048 && options["num_predict"] as? Int == 96 &&
                    options["temperature"] as? Int == 0 && options["seed"] as? Int == 0 && body["messages"] == nil,
                    "Native prompt wrapping or generation options changed")
        for engine in [RuntimeID.llamaCPP, .mlx, .splash, .ds4] {
            let fixture = BenchmarkFixtureStream([Data((sseText + sseEnd + sseDone).utf8)])
            let exact = engine == .mlx ? "default_model" : "/exact/local model.gguf"
            _ = try await BenchmarkStream(transport: fixture).generate(request(engine, model: exact))
            let calls = await fixture.recorded()
            let body = try JSONSerialization.jsonObject(with: calls[0].httpBody!) as! [String: Any]
            let options = body["stream_options"] as? [String: Bool]
            try require(calls.count == 1 && calls[0].url?.path == "/v1/completions" &&
                        body["model"] as? String == exact && body["prompt"] as? String == request().prompt &&
                        body["temperature"] as? Int == 0 && body["max_tokens"] as? Int == 96 &&
                        body["stream"] as? Bool == true && options?["include_usage"] == true &&
                        body["messages"] == nil && body["options"] == nil,
                        "Compatible generation did not send the exact plain prompt and model")
        }
    }

    private static func incrementalSSEAndTTFT() async throws {
        let empty = #"data: {"choices":[{"index":0,"text":"","finish_reason":null}],"usage":null}"#
        let unicode = "data: {\"choices\":[{\"index\":0,\"text\":\"é🦊\",\"finish_reason\":null}]}"
        let usage = #"data: {"choices":[],"usage":{"prompt_tokens":12,"completion_tokens":3},"timings":{"prompt_n":4,"predicted_n":3,"prompt_ms":0.5,"predicted_ms":2.25}}"#
        let wire = ": heartbeat\r\n\r\n" + empty + "\r\n\r\n" + unicode + "\r\n\r\n" + sseEnd + usage + "\n\n" + sseDone
        // Single-byte chunks split UTF-8 code points, CRLF and every JSON boundary.
        let fixture = BenchmarkFixtureStream(Data(wire.utf8).map { Data([$0]) })
        let clock = BenchmarkFixtureClock()
        let result = try await BenchmarkStream(transport: fixture, now: { clock.now() }).generate(request(.llamaCPP))
        try require(result.text == "é🦊" && result.firstTokenMS == 5 && result.elapsedMS == 10,
                    "Empty events or chunk boundaries corrupted text or TTFT")
        try require(result.promptTokens == 12 && result.generatedTokens == 3 && result.serverPrefillMS == 0.5 && result.serverDecodeMS == 2.25,
                    "SSE usage or server timings were lost")
        let multiline = "data: {\"choices\":\n" + "data: [{\"index\":0,\"text\":\"ok\",\"finish_reason\":\"stop\"}]}\n\n" + sseDone
        let result2 = try await BenchmarkStream(transport: BenchmarkFixtureStream([Data(multiline.utf8)])).generate(request(.ds4))
        try require(result2.text == "ok", "Multiline SSE data was not joined correctly")
    }

    private static func authoritativeCountsOnly() async throws {
        let fixture = BenchmarkFixtureStream([Data((sseText + sseEnd + sseDone).utf8)])
        let result = try await BenchmarkStream(transport: fixture).generate(request(.mlx))
        try require(result.promptTokens == nil && result.generatedTokens == nil, "Missing usage was estimated from text")
        let timings = #"data: {"choices":[],"timings":{"prompt_n":0,"predicted_n":2,"prompt_ms":0,"predicted_ms":1}}"# + "\n\n"
        let result2 = try await BenchmarkStream(transport: BenchmarkFixtureStream([Data((sseText + sseEnd + timings + sseDone).utf8)])).generate(request(.llamaCPP))
        try require(result2.promptTokens == nil && result2.generatedTokens == 2, "Uncached prefill counts were mistaken for full prompt usage")
        let cached = #"data: {"choices":[],"usage":{"prompt_tokens":70,"completion_tokens":2,"prompt_tokens_details":{"cached_tokens":64}}}"# + "\n\n"
        let isolated = BenchmarkFixtureStream([Data((sseText + sseEnd + cached + sseDone).utf8)])
        var salted = request(.splash)
        salted.cacheSalt = "test-salt"
        let cachedResult = try await BenchmarkStream(transport: isolated).generate(salted)
        let sent = await isolated.recorded()
        let body = try JSONSerialization.jsonObject(with: sent[0].httpBody!) as? [String: Any]
        try require(body?["cache_salt"] as? String == "test-salt" && cachedResult.cachedPromptTokens == 64,
                    "Prefix control or observed reuse was lost")
        let reasoning = #"data: {"choices":[{"index":0,"delta":{"reasoning_content":"ignore"}}]}"# + "\n\n"
        let answer = #"data: {"choices":[{"index":0,"delta":{"content":"50"},"finish_reason":"stop"}]}"# + "\n\n"
        let chat = BenchmarkFixtureStream([Data((reasoning + answer + sseDone).utf8)])
        var thinking = request(.splash)
        thinking.chatEffort = .low
        let reply = try await BenchmarkStream(transport: chat).generate(thinking)
        let requests = await chat.recorded()
        let fields = try JSONSerialization.jsonObject(with: requests[0].httpBody!) as? [String: Any]
        try require(requests[0].url?.path == "/v1/chat/completions" && fields?["prompt"] == nil &&
                    fields?["reasoning_effort"] as? String == "low" && reply.text == "50" &&
                    BenchmarkSuite.Workload.swift.score(reply, thinking: .low) == .passed, "Reasoning leaked into scoring")
        let cutoff = #"data: {"choices":[{"index":0,"delta":{},"finish_reason":"length"}]}"# + "\n\n"
        let incomplete = BenchmarkFixtureStream([Data((reasoning + cutoff + sseDone).utf8)])
        let truncated = try await BenchmarkStream(transport: incomplete).generate(thinking)
        try require(truncated.text.isEmpty && BenchmarkSuite.Workload.swift.score(truncated, thinking: .low) == .tokenLimit,
                    "Truncation during reasoning must not become an answer or abort a complete stream")
        let native = #"{"response":"ok","done":true}"#
        let result3 = try await BenchmarkStream(transport: BenchmarkFixtureStream([Data(native.utf8)], native: true)).generate(request())
        try require(result3.promptTokens == nil && result3.generatedTokens == nil && result3.finishReason == "done",
                    "Native done flag or absent metrics were misrepresented")
    }

    private static func malformedStreamsFailClosed() async throws {
        let badNative = [
            nativeText,
            nativeText + "{bad json}\n",
            nativeText + #"{"error":"private path"}"# + "\n",
            nativeText + #"{"response":"","done":1}"# + "\n",
            nativeText + #"{"response":"","done":true,"eval_count":-1}"# + "\n",
            nativeText + #"{"response":"","done":true,"eval_count":true}"# + "\n",
            nativeText + #"{"response":"","done":true,"eval_count":1.5}"# + "\n",
            nativeText + #"{"response":"","done":true,"eval_duration":-1}"# + "\n",
            nativeText + #"{"done":true}"# + "\n",
            nativeEnd,
            nativeText + nativeEnd + nativeEnd,
            nativeText + #"{"response":"","done":true,"done_reason":"error"}"# + "\n"
        ]
        for wire in badNative {
            try await reject { _ = try await BenchmarkStream(transport: BenchmarkFixtureStream([Data(wire.utf8)], native: true)).generate(request()) }
        }
        let badSSE = [
            sseText + sseEnd,
            sseText + sseDone,
            sseEnd + sseDone,
            sseText + sseEnd + "data: [DONE]\n",
            sseText + sseEnd + sseDone + sseText,
            "event: error\ndata: private path\n\n",
            #"data: {"error":{"message":"private path"}}"# + "\n\n",
            #"data: {"choices":[{"index":1,"text":"hello","finish_reason":"stop"}]}"# + "\n\n" + sseDone,
            #"data: {"choices":[{"text":"hello","finish_reason":"stop"}]}"# + "\n\n" + sseDone,
            #"data: {"choices":[{"index":0,"text":"hello","finish_reason":"content_filter"}]}"# + "\n\n" + sseDone,
            sseText + sseEnd + #"data: {"choices":[],"usage":{"completion_tokens":true}}"# + "\n\n" + sseDone,
            sseText + sseEnd + #"data: {"choices":[],"usage":{"completion_tokens":2},"timings":{"predicted_n":3}}"# + "\n\n" + sseDone,
            "not SSE\n\n" + sseText + sseEnd + sseDone
        ]
        for wire in badSSE {
            try await reject { _ = try await BenchmarkStream(transport: BenchmarkFixtureStream([Data(wire.utf8)])).generate(request(.splash)) }
        }
        let invalidUTF8 = BenchmarkFixtureStream([Data([0xff, 10])], native: true)
        try await reject { _ = try await BenchmarkStream(transport: invalidUTF8).generate(request()) }
        let aborted = BenchmarkFixtureStream([Data((nativeText + nativeEnd).utf8)], native: true, abort: true)
        try await reject { _ = try await BenchmarkStream(transport: aborted).generate(request()) }
    }

    private static func invalidRequestsNeverSend() async throws {
        let fixture = BenchmarkFixtureStream([])
        let stream = BenchmarkStream(transport: fixture)
        for engine in RuntimeID.allCases where ![.ollama, .llamaCPP, .mlx, .splash, .ds4].contains(engine) {
            try await reject { _ = try await stream.generate(request(engine)) }
        }
        for port in [Int.min, -1, 0, 65536, Int.max] {
            try await reject { _ = try await stream.generate(request(port: port)) }
        }
        for context in [Int.min, -1, 0, 1_048_577, Int.max] {
            try await reject { _ = try await stream.generate(request(context: context)) }
        }
        for maximum in [Int.min, -1, 0, 2049, 65_537, Int.max] {
            try await reject { _ = try await stream.generate(request(maxTokens: maximum)) }
        }
        for model in ["", "line\nbreak", String(repeating: "a", count: 4097)] {
            try await reject { _ = try await stream.generate(request(model: model)) }
        }
        for prompt in ["", String(repeating: "a", count: 512 * 1024 + 1)] {
            try await reject { _ = try await stream.generate(request(prompt: prompt)) }
        }
        try require(await fixture.recorded().isEmpty, "Invalid benchmark requests reached a transport")
    }

    private static func boundedResponsesAndHTTPPolicy() async throws {
        let fixtures = [
            BenchmarkFixtureStream([], status: 302, responseURL: URL(string: "http://127.0.0.1:18473/v1/completions")),
            BenchmarkFixtureStream([], status: 401),
            BenchmarkFixtureStream([], mime: "application/json"),
            BenchmarkFixtureStream([], responseURL: URL(string: "http://example.invalid/private")),
            BenchmarkFixtureStream([], responseURL: URL(string: "http://127.0.0.1:18474/v1/completions")),
            BenchmarkFixtureStream([], contentLength: BenchmarkStream.maximumResponseBytes + 1),
            BenchmarkFixtureStream([Data(repeating: 32, count: BenchmarkStream.maximumResponseBytes + 1)]),
            BenchmarkFixtureStream([Data(repeating: 32, count: 1024 * 1024 + 1)]),
            // Bytes must be bounded across chunks, not just against Content-Length or a single packet.
            BenchmarkFixtureStream(Array(repeating: Data(String(repeating: ":" + String(repeating: " ", count: 1022) + "\n", count: 1024).utf8), count: 9))
        ]
        for fixture in fixtures {
            try await reject { _ = try await BenchmarkStream(transport: fixture).generate(request(.llamaCPP)) }
        }
    }

    private static func cancellationDisconnects() async throws {
        let fixture = BenchmarkCancellationStream()
        let task = Task { try await BenchmarkStream(transport: fixture).generate(request()) }
        await fixture.waitUntilStarted()
        task.cancel()
        do { _ = try await task.value; throw BenchmarkStreamCheckFailure(message: "Cancelled benchmark succeeded") }
        catch is CancellationError {}
        try require(await fixture.wasInterrupted(), "Cancellation did not interrupt the active transport")
        let unused = BenchmarkFixtureStream([])
        let alreadyCancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await BenchmarkStream(transport: unused).generate(request())
        }
        do { _ = try await alreadyCancelled.value; throw BenchmarkStreamCheckFailure(message: "Pre-cancelled benchmark succeeded") }
        catch is CancellationError {}
        try require(await unused.recorded().isEmpty, "Pre-cancelled benchmark opened a transport")
    }
}

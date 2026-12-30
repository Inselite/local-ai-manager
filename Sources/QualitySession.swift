import Foundation

/// Serial, one cache namespace per exercise. Never uses an existing server or
/// retries a generation. The counting endpoint renders the same chat request.
final class QualitySession {
    typealias Post = (_ countOnly: Bool, _ body: [String: Any]) async throws -> [String: Any]
    private let post: Post
    private let model: String
    private let settings: BenchmarkSuite.Settings
    private let context: Int
    private let namespace = UUID().uuidString
    private let engine: RuntimeID
    private var previousNamespace: String?
    private(set) var steps: [QualityStep] = []

    init(engine: RuntimeID, model: String, settings: BenchmarkSuite.Settings, context: Int, post: @escaping Post) {
        self.engine = engine
        self.model = model
        self.settings = settings
        self.context = context
        self.post = post
    }

    private func request(_ messages: [[String: Any]], schema: [String: Any]?, tools: [[String: Any]]?, salt: String?) -> [String: Any] {
        let thinking = settings.thinking != .off
        var body: [String: Any] = ["model": model, "messages": messages, "temperature": 0, "stream": false,
                                   "max_tokens": settings.maxTokens, "reasoning_effort": thinking ? settings.thinking.rawValue : "none",
                                   "chat_template_kwargs": ["enable_thinking": thinking]]
        if engine == .llamaCPP {
            // One private slot. A new exercise or an isolated replay must not use
            // prior KV state. Verify actual cache use from usage, not the flag.
            body["cache_prompt"] = previousNamespace == (salt ?? namespace)
            body["prompt_hints"] = false
        } else {
            body["cache_salt"] = salt ?? namespace
        }
        if let schema {
            body["response_format"] = ["type": "json_schema", "json_schema": ["name": "answer", "strict": true, "schema": schema]] as [String: Any]
        }
        if let tools {
            body["tools"] = tools
            body["tool_choice"] = "auto"
            body["parallel_tool_calls"] = false
        }
        return body
    }

    func count(_ messages: [[String: Any]], schema: [String: Any]) async throws -> Int {
        try Task.checkCancellation()
        let response = try await post(true, request(messages, schema: schema, tools: nil, salt: nil))
        guard let count = NativeStatus.bytes(response["input_tokens"]), (1...1_048_576).contains(count) else {
            throw RuntimeError("The server did not return a valid chat token count.")
        }
        return Int(count)
    }

    func chat(_ messages: [[String: Any]], schema: [String: Any]? = nil, tools: [[String: Any]]? = nil,
              salt: String? = nil) async throws -> QualityReply {
        try Task.checkCancellation()
        guard context > settings.maxTokens else { throw RuntimeError("Missing prompt budget.") }
        guard steps.count < 8 else { throw RuntimeError("Quality exercise exceeded its turn limit.") }
        let body = request(messages, schema: schema, tools: tools, salt: salt)
        let start = DispatchTime.now().uptimeNanoseconds
        let response = try await post(false, body)
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        try Task.checkCancellation()
        guard response["model"] as? String == model,
              let choices = response["choices"] as? [[String: Any]], choices.count == 1,
              let finish = choices[0]["finish_reason"] as? String, ["stop", "length", "tool_calls"].contains(finish),
              let message = choices[0]["message"] as? [String: Any], message["role"] as? String == "assistant",
              let usage = response["usage"] as? [String: Any],
              let prompt = NativeStatus.bytes(usage["prompt_tokens"]), prompt > 0, prompt <= UInt64(context - settings.maxTokens),
              let output = NativeStatus.bytes(usage["completion_tokens"]), output <= UInt64(settings.maxTokens) else {
            throw RuntimeError("Invalid model identity, protocol or token budget in the quality response.")
        }
        let details = usage["prompt_tokens_details"] as? [String: Any]
        let cached = NativeStatus.bytes(details?["cached_tokens"])
        guard (cached ?? 0) <= prompt else { throw RuntimeError("Invalid cached token count.") }
        steps.append(.init(elapsedMS: elapsed, promptTokens: Int(prompt), completionTokens: Int(output), cachedTokens: cached.map(Int.init)))
        previousNamespace = salt ?? namespace
        let calls = message["tool_calls"] as? [[String: Any]] ?? []
        if finish != "length" {
            guard (message["tool_calls"] == nil || message["tool_calls"] is NSNull || message["tool_calls"] is [[String: Any]]),
                  (finish == "tool_calls") == !calls.isEmpty, calls.isEmpty || tools != nil else {
                throw RuntimeError("Unexpected tool payload in the quality response.")
            }
        }
        return QualityReply(text: message["content"] as? String ?? "", finish: finish, calls: calls)
    }
}

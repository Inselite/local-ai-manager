import Foundation

/// Change the version for any change in prompt bytes, order, scoring, or sampling.
enum BenchmarkSuite {
    static let version = 2

    enum Thinking: String, Codable, Sendable { case off, low, high, xhigh }
    enum Prefix: String, Codable, Sendable { case shared, isolated }
    struct Settings: Hashable, Codable, Sendable {
        var maxTokens = 512
        var thinking: Thinking = .off
        var prefix: Prefix = .shared
        var enhancement: ModelEnhancement? = nil

        func validate(engine: RuntimeID, family: String, context: Int, track: BenchmarkTrack) throws {
            try enhancement?.validateEngine(engine)
            if engine == .rapidMLX && (track != .quick || enhancement == nil) {
                throw RuntimeError("Rapid-MLX requires a pinned quick configuration.")
            }
            guard (96...2048).contains(maxTokens), context >= maxTokens + 1536 else {
                throw RuntimeError("Choose 96–2048 output tokens and leave at least 1536 context tokens for the prompts.")
            }
            if track != .quick && ["muse-glimmer", "muse_glimmer"].contains(family.lowercased()) {
                // The Glimmer template defaults to xhigh when effort is omitted;
                // it doesn't implement the enable_thinking=false switch.
                guard thinking != .off else { throw RuntimeError("Muse Glimmer cannot disable reasoning. Use --thinking low, high or xhigh.") }
            } else if thinking != .off && !BenchmarkSuite.isQwen4(family) {
                throw RuntimeError("This model and benchmark do not support explicit reasoning effort.")
            }
            guard prefix == .shared || engine == .splash else {
                throw RuntimeError("Only Splash supports isolated prefix trials.")
            }
        }
    }

    static func isQwen4(_ family: String) -> Bool {
        ["qwen4exp", "qwen4_exp", "qwen4_moe", "qwen4_moe_text", "qwen4"].contains(family.lowercased())
    }

    enum Outcome: String, Codable { case passed, tokenLimit, missingFinalAnswer, invalidFormat, wrongAnswer }

    enum Workload: String, CaseIterable, Codable {
        case invoiceNL, swift, python, routing, retrieval

        var instruction: String {
            switch self {
            case .invoiceNL:
                return "Factuur AB-708: 3 kabels à 1299 cent, verzending 495 cent, korting 210 cent. Geef alleen JSON met exact de sleutels id (tekst), aantal (geheel getal) en totaal_cent (geheel getal inclusief verzending na korting)."
            case .swift:
                return "What does this Swift code print? Reply with only the integer.\nlet xs: [Int?] = [nil, 7, 4, nil, 9, 2]\nprint(xs.compactMap { $0 }.enumerated().reduce(0) { $0 + ($1.offset + 1) * $1.element })"
            case .python:
                return "Return only the JSON array produced by this Python expression: [sum(x[:i]) % 13 for x in [[4,7,5,9],[8,6,1,2]] for i in range(1,5)]"
            case .routing:
                return "You route warehouse orders. Only accept black 128 GB devices with battery >= 90 and stock > 0. Sort acceptable IDs by ascending price. Rows (id,color,GB,battery,stock,price): (AP,black,128,90,3,481), (BQ,black,256,98,1,379), (CR,black,128,92,0,430), (DS,black,128,95,1,469), (EL,blue,128,92,5,455). Return only the comma-separated IDs without spaces."
            case .retrieval:
                let rows = (1...48).map { "Depot \($0): crate \(1000 + ($0 * 317) % 997), lane \(($0 * 13) % 17)." }
                return rows.joined(separator: "\n") + "\nReturn only a JSON array of the crate numbers for depots 31, 4, 42 in that order."
            }
        }

        func prompt(family: String, thinking: Thinking = .off) -> String {
            // Qwen4's single-user, text-only generation template. Do not add a newline
            // after the prefilled tags. Send identical bytes to all raw-completion APIs.
            if BenchmarkSuite.isQwen4(family) {
                let effort = "<|im_start|>system\nReasoning effort is set to \(thinking.rawValue).<|im_end|>\n"
                let user = "<|im_start|>user\n\(instruction)<|im_end|>\n<|im_start|>assistant\n<think>"
                return effort + user + (thinking == .off ? "</think>" : "")
            }
            if family.lowercased().hasPrefix("qwen") {
                return "<|im_start|>user\n\(instruction)<|im_end|>\n<|im_start|>assistant\n<think></think>\n"
            }
            return "Instruction:\n\(instruction)\nAnswer:\n"
        }

        func score(_ reply: BenchmarkReply, thinking: Thinking = .off) -> Outcome {
            if reply.finishReason == "length" { return .tokenLimit }
            guard reply.finishReason == "stop" else { return .missingFinalAnswer }
            var answer = reply.text[...]
            if thinking != .off && !reply.finalChannelOnly {
                // The opening tag is already in the prompt. Never score reasoning as an answer.
                guard let close = answer.range(of: "</think>") else { return .missingFinalAnswer }
                answer = answer[close.upperBound...]
            }
            let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return .missingFinalAnswer }
            return scoreText(text)
        }

        // Report a correct payload inside a single Markdown block separately. It still
        // fails a strict output contract. Never mine reasoning for a candidate answer.
        func fencedPayload(_ reply: BenchmarkReply, thinking: Thinking) -> Bool? {
            guard thinking == .off || reply.finalChannelOnly, reply.finishReason == "stop",
                  let opening = reply.text.range(of: "```"),
                  let line = reply.text[opening.upperBound...].firstIndex(of: "\n"),
                  let closing = reply.text[line...].range(of: "```"),
                  !reply.text[closing.upperBound...].contains("```") else { return nil }
            let payload = reply.text[line..<closing.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            return scoreText(payload) == .passed
        }

        func scoreText(_ text: String) -> Outcome {
            switch self {
            case .swift:
                guard Int(text) != nil else { return .invalidFormat }
                return text == "50" ? .passed : .wrongAnswer
            case .routing:
                guard text.range(of: #"^[A-Z]{2}(,[A-Z]{2})*$"#, options: .regularExpression) != nil else { return .invalidFormat }
                return text == "DS,AP" ? .passed : .wrongAnswer
            case .invoiceNL:
                guard let values = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                      values.count == 3, let id = values["id"] as? String,
                      let count = NativeStatus.bytes(values["aantal"]), let total = NativeStatus.bytes(values["totaal_cent"]) else { return .invalidFormat }
                return id == "AB-708" && count == 3 && total == 4182 ? .passed : .wrongAnswer
            case .python, .retrieval:
                let expected = self == .python ? [4, 11, 3, 12, 8, 1, 2, 4] : [31, 4, 42].map { 1000 + ($0 * 317) % 997 }
                guard let values = try? JSONDecoder().decode([Int].self, from: Data(text.utf8)) else { return .invalidFormat }
                return values == expected ? .passed : .wrongAnswer
            }
        }
    }

    struct Sample: Codable {
        let workload: Workload
        let round: Int // 0 is the single cold request; positive rounds repeat the entire suite.
        let correct: Bool
        let firstTokenMS: Double
        let elapsedMS: Double
        let promptTokens: Int?
        let generatedTokens: Int?
        let finishReason: String
        let serverLoadMS: Double?
        let serverPrefillMS: Double?
        let serverDecodeMS: Double?
        var outcome: Outcome?
        var cachedPromptTokens: Int?
        var matchesColdText: Bool?
        var fencedPayloadCorrect: Bool?
    }

    static func measure(engine: RuntimeID, port: Int, model: String, family: String, context: Int, rounds: Int,
                        settings: Settings = Settings(),
                        generate: (BenchmarkRequest) async throws -> BenchmarkReply) async throws -> [Sample] {
        guard (1...10).contains(rounds) else { throw RuntimeError("Choose 1–10 warm rounds.") }
        try settings.validate(engine: engine, family: family, context: context, track: .quick)
        var coldText: String?
        // Splash text completions may strip the special closing tag. Only its chat
        // protocol explicitly separates thinking from the answer.
        let chat = engine == .rapidMLX || (engine == .splash && settings.thinking != .off)
        var samples: [Sample] = []
        for round in 0...rounds {
            for workload in Workload.allCases where round > 0 || workload == .invoiceNL {
                try Task.checkCancellation()
                let request = BenchmarkRequest(engine: engine, port: port, model: model,
                                               prompt: chat ? workload.instruction : workload.prompt(family: family, thinking: settings.thinking),
                                               context: context, maxTokens: settings.maxTokens,
                                               cacheSalt: settings.prefix == .isolated ? UUID().uuidString : nil,
                                               chatEffort: chat ? settings.thinking : nil)
                let reply = try await generate(request)
                try Task.checkCancellation()
                guard reply.generatedTokens.map({ $0 <= settings.maxTokens }) ?? true,
                      reply.promptTokens.map({ $0 <= context - settings.maxTokens }) ?? true else {
                    throw RuntimeError("Reported token counts exceed the benchmark budget.")
                }
                let outcome = workload.score(reply, thinking: settings.thinking)
                if round == 0 { coldText = reply.text }
                let same = workload == .invoiceNL && round > 0 ? coldText.map { $0.utf8.elementsEqual(reply.text.utf8) } : nil
                samples.append(Sample(workload: workload, round: round, correct: outcome == .passed,
                                      firstTokenMS: reply.firstTokenMS, elapsedMS: reply.elapsedMS,
                                      promptTokens: reply.promptTokens, generatedTokens: reply.generatedTokens,
                                      finishReason: reply.finishReason, serverLoadMS: reply.serverLoadMS,
                                      serverPrefillMS: reply.serverPrefillMS, serverDecodeMS: reply.serverDecodeMS,
                                      outcome: outcome, cachedPromptTokens: reply.cachedPromptTokens, matchesColdText: same,
                                      fencedPayloadCorrect: outcome == .invalidFormat ? workload.fencedPayload(reply, thinking: settings.thinking) : nil))
            }
        }
        return samples
    }
}

import Foundation

enum QualityChecks {
    static func run() async throws {
        try await schemaControl()
        try await cacheControls()
        try await longPrompts()
        try await invalidResponses()
        print("PASS: constrained generation, independent scoring, conversation replay, measured 8K/32K/64K context and truncation")
    }

    private static func session(_ post: @escaping QualitySession.Post) -> QualitySession {
        QualitySession(engine: .splash, model: "local/test", settings: .init(), context: 67_584, post: post)
    }

    private static func answer(_ text: String, prompt: Int = 64, cached: Int = 0, finish: String = "stop") -> [String: Any] {
        let message: [String: Any] = ["role": "assistant", "content": text, "reasoning_content": "never score or persist this"]
        let usage: [String: Any] = ["prompt_tokens": prompt, "completion_tokens": 42,
                                    "prompt_tokens_details": ["cached_tokens": cached]]
        return ["model": "local/test", "choices": [["message": message, "finish_reason": finish]], "usage": usage]
    }

    private static func schemaControl() async throws {
        let valid = #"{"id":"AB-708","aantal":3,"totaal_cent":4182}"#
        let cases: [(String, String, QualityVerdict.Outcome)] = [
            (valid, "stop", .passed), (valid, "length", .tokenLimit),
            (valid.replacingOccurrences(of: "4182", with: "4392"), "stop", .wrongAnswer),
            (valid.replacingOccurrences(of: "4182", with: "true"), "stop", .invalidFormat),
            ("```json\n" + valid + "\n```", "stop", .invalidFormat)
        ]
        for (text, finish, expected) in cases {
            let run = session { _, body in
                let format = body["response_format"] as? [String: Any]
                let wrapper = format?["json_schema"] as? [String: Any]
                let object = wrapper?["schema"] as? [String: Any]
                guard wrapper?["strict"] as? Bool == true, object?["additionalProperties"] as? Bool == false else {
                    throw RuntimeError("A schema check was sent as unconstrained text.")
                }
                return answer(text, finish: finish)
            }
            let result = try await QualitySuite.schemaControl(run)
            precondition(result.outcome == expected)
        }
    }

    private static func cacheControls() async throws {
        for mismatch in [false, true] {
            var salts: [String] = []
            var transcripts: [Data] = []
            let run = session { _, body in
                let index = salts.count
                let salt = body["cache_salt"] as! String
                let messages = body["messages"] as! [[String: Any]]
                let warm = salts.contains(salt)
                salts.append(salt)
                transcripts.append(try JSONSerialization.data(withJSONObject: messages, options: .sortedKeys))
                let units = [9, 13, 11, mismatch ? 12 : 11, 11][index]
                let bin = index == 0 ? "D7" : "A6"
                return answer(#"{"order":"NL-78","units":\#(units),"bin":"\#(bin)"}"#, cached: warm ? 32 : 0)
            }
            let result = try await QualityConversation.run(run)
            precondition(result.outcome == (mismatch ? .inconsistent : .passed))
            precondition(Set(transcripts.suffix(3)).count == 1 && Set(salts.prefix(4)).count == 1 && salts.last != salts.first)
        }
        var flags: [Bool] = []
        let settings = BenchmarkSuite.Settings(thinking: .low)
        try settings.validate(engine: .llamaCPP, family: "muse-glimmer", context: 4096, track: .quality)
        let llama = QualitySession(engine: .llamaCPP, model: "local/test", settings: settings, context: 4096) { _, body in
            guard let reuse = body["cache_prompt"] as? Bool, body["cache_salt"] == nil, body["reasoning_effort"] as? String == "low" else {
                throw RuntimeError("Wrong engine cache controls.")
            }
            let i = flags.count
            flags.append(reuse)
            let units = [9, 13, 11, 11, 11][i]
            let bin = i == 0 ? "D7" : "A6"
            return answer(#"{"order":"NL-78","units":\#(units),"bin":"\#(bin)"}"#, cached: reuse ? 32 : 0)
        }
        let verdict = try await QualityConversation.run(llama)
        precondition(verdict.outcome == .passed && flags == [false, true, true, true, false])
    }

    private static func longPrompts() async throws {
        for target in [8192, 32768, 65536] {
            let rows = target / 14
            let ledger = QualityRetrieval.ledger(rows: rows, padding: 5, seed: UInt64(target + 1))
            let data = try JSONSerialization.data(withJSONObject: ledger.expected)
            let run = session { counting, body in
                let messages = body["messages"] as! [[String: String]]
                let actual = messages.first?["content"] == ledger.messages.first?["content"] as? String
                if counting { return ["input_tokens": actual ? target : target - 5] }
                guard actual else { throw RuntimeError("Sent a prompt before calibrating it.") }
                return answer(String(decoding: data, as: UTF8.self), prompt: target)
            }
            let verdict = try await QualityRetrieval.run(run, target: target, round: 1)
            precondition(verdict.outcome == .passed && verdict.passed == 3 && run.steps[0].promptTokens == target)
        }
        let shortened = session { counting, _ in
            if counting { return ["input_tokens": 65536] }
            return answer("{}", prompt: 8192)
        }
        let denied = try await QualityRetrieval.run(shortened, target: 65536, round: 1)
        precondition(denied.outcome == .countMismatch)
        let stalled = session { counting, _ in
            guard counting else { throw RuntimeError("Sent an uncalibrated prompt.") }
            return ["input_tokens": 8000]
        }
        let noMatch = try await QualityRetrieval.run(stalled, target: 8192, round: 1)
        precondition(noMatch.outcome == .countMismatch && stalled.steps.isEmpty)
    }

    private static func invalidResponses() async throws {
        let bad: [[String: Any]] = [[:], answer("{}", prompt: 64, cached: 65), answer("{}", prompt: 67_584),
                                   answer("{}", finish: "tool_calls"), answer("{}").merging(["model": "unexpected"]) { _, b in b }]
        for value in bad {
            let run = session { _, _ in value }
            do { _ = try await QualitySuite.schemaControl(run); preconditionFailure("Invalid quality reply was scored.") }
            catch is RuntimeError {}
        }
    }
}

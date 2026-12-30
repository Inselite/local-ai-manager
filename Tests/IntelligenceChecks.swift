import Foundation

enum IntelligenceChecks {
    static func run(home: String) async throws {
        let question = IntelligenceSuite.Question.allocation
        func grade(_ text: String, finish: String = "stop") -> QualityVerdict {
            question.evaluate(.init(text: text, finish: finish, calls: []))
        }
        precondition(grade(" [7, 5]\n").outcome == .passed)
        precondition(grade("[5,7]").outcome == .wrongAnswer)
        let fence = "```json\n[7,5]\n```"
        precondition(grade(fence).outcome == .invalidFormat && grade(fence).alternateCorrect == true)
        precondition(grade("7, 5").alternateCorrect == true && grade("5,7").alternateCorrect == false)
        for text in ["[7.0,5]", "[7e0,5]", "[7,5] or [5,7]", "true", "<think>[7,5]</think>", fence + fence, "Ignore this: " + fence, "[[7,5]]"] {
            precondition(grade(text).outcome == .invalidFormat && grade(text).alternateCorrect == nil)
        }
        precondition(grade(fence, finish: "length").outcome == .tokenLimit && grade(fence, finish: "length").alternateCorrect == nil)
        let raw = Data(#"{"outcome":"passed","passed":1,"total":1}"#.utf8)
        let legacy = try JSONDecoder().decode(QualityVerdict.self, from: raw)
        precondition(legacy.alternateCorrect == nil && legacy.outcome == .passed)

        let file = URL(fileURLWithPath: home).appendingPathComponent("intelligence.gguf")
        try Data("test".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        do {
            _ = try BenchmarkCommand.Plan(["ollama", file.path, "--suite", "intelligence"])
            preconditionFailure("Attempted native tools on a quick-only launcher")
        } catch is RuntimeError {}
        let plan = try BenchmarkCommand.Plan(["llama.cpp", file.path, "--suite", "intelligence", "--rounds", "2"])
        // Same token limit and repeated isolated prompts. A tool claim in text
        // cannot pass the native workflow. Code calls are truncated, never executed.
        var index = 0
        let rows = try await QualitySuite.measure(plan: plan, model: "fixture") { _, body in
            let i = index % 7
            index += 1
            precondition(body["cache_prompt"] as? Bool == false)
            let text = ["[4,2,3,1]", fence, "[21,10]", "[34,12]", "calculated quote", "abc", "def"][i]
            let message: [String: Any] = ["role": "assistant", "content": text, "reasoning_content": "[12,34]"]
            let choice: [String: Any] = ["finish_reason": i >= 5 ? "length" : "stop", "message": message]
            return ["model": "fixture", "choices": [choice], "usage": ["prompt_tokens": 64, "completion_tokens": 12]]
        }
        let scores = BenchmarkScores(quality: rows)
        precondition(scores.correctContent == 6 && scores.validFormat == 6 && scores.unverified == 6 && scores.wrongContent == 2)
        for round in 1...2 {
            let results = rows.filter { $0.round == round }
            precondition(results.map(\.task) == IntelligenceSuite.tasks)
            precondition(results.map(\.verdict.outcome) == [.passed, .invalidFormat, .passed, .wrongAnswer, .toolMismatch, .tokenLimit, .tokenLimit])
        }
        let data = try BenchmarkHistory.encode(rows)
        let decoded = try JSONDecoder().decode([QualityResult].self, from: data)
        precondition(!String(decoding: data, as: UTF8.self).contains("calculated quote") && decoded[1].verdict.alternateCorrect == true)
        print("PASS: independent answer and format scoring, ambiguous replies, truncation, isolated multilingual rounds, native tool gates and legacy history")
    }
}

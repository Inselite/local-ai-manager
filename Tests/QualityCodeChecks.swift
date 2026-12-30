import Foundation

private struct QualityCodeCheckFailure: Error { let message: String }

enum QualityCodeChecks {
    static func run() async throws {
        try grammar()
        try await formatAndCutoff()
        try await cancellation()
        try await runtimeProof()
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw QualityCodeCheckFailure(message: message) }
    }

    private static func reply(_ expression: String) throws -> QualityReply {
        let data = try JSONSerialization.data(withJSONObject: ["expression": expression], options: [.sortedKeys, .withoutEscapingSlashes])
        return QualityReply(text: String(decoding: data, as: UTF8.self), finish: "stop", calls: [])
    }

    private static func grammar() throws {
        let bad = [
            "", "price; exit(0)", "import os", "__import__(price)", "print(price)",
            "price.description", "price[0]", "min.__call__(1,2)", "open(1)",
            "'price'", "\"price\"", "price # comment", "price /* comment */", "price // comment",
            "price ** 2", "price ^ 2", "price << 1", "price % 2", "price if discount else 0",
            "price for price in discount", "lambda: price", "min(1)", "max(1,2,3)", "min(1,)",
            "price +", "1price", "price discount", "price()", "1_000", "1e3", "1.5", "0x10",
            "1000001", "999999999999999999999999999999999999999", "price\n+ 1", "prіce",
            "price / 0", "price // 0", "price / discount", "price // discount",
            String(repeating: "(", count: 25) + "price" + String(repeating: ")", count: 25),
            String(repeating: "-", count: 25) + "price",
            String(repeating: "1+", count: 96) + "1", String(repeating: " ", count: 513),
            "1000000 * 1000000 * 1000000", "1000000 * 1000000 * 1000000 * 1000000"
        ]
        for language in [QualityCode.Language.swift, .python] {
            for expression in bad {
                try require(!QualityCode.accepts(expression, language: language), "Unsafe expression accepted.")
            }
            for expression in ["price", "000001", "min(price, max(0, discount))", "-(1-2)", "price * 1000000"] {
                try require(QualityCode.accepts(expression, language: language), "Bounded arithmetic rejected.")
            }
            let division = language == .swift ? "/" : "//"
            try require(QualityCode.accepts("price * (100 - min(100, max(0, discount))) \(division) 100", language: language),
                        "Correct bounded expression rejected.")
            try require(!QualityCode.accepts("(discount - 200) \(division) 2", language: language), "Negative division accepted.")
            try require(!QualityCode.accepts("price \(division) max(0,discount)", language: language), "Possible zero divisor accepted.")
        }
        try require(!QualityCode.accepts("price // 100", language: .swift), "Swift accepted Python division.")
        try require(!QualityCode.accepts("price / 100", language: .python), "Python accepted floating division.")
        try require(!QualityCode.accepts("price / / 100", language: .python), "Split division token accepted.")
    }

    private static func formatAndCutoff() async throws {
        for text in [
            #"{"expression":"price","expression":"price"}"#,
            #"{"expression":"price","extra":0}"#, #"{"expression":1}"#,
            #"{"expression":"\u0070rice"}"#, #"{"expression":"price"} trailing"#,
            "{\"expression\":\"price\t+1\"}", "```json\n{\"expression\":\"price\"}\n```",
            String(repeating: " ", count: 2049)
        ] {
            let verdict = try await QualityCode.evaluate(QualityReply(text: text, finish: "stop", calls: []), language: .swift)
            try require(verdict.outcome == .invalidFormat && verdict.passed == 0, "Non-strict response accepted.")
        }
        for finish in ["length", "tool_calls", "", "content_filter"] {
            let verdict = try await QualityCode.evaluate(QualityReply(text: #"{"expression":"price"}"#, finish: finish, calls: []), language: .swift)
            try require(verdict.outcome == (finish == "length" ? .tokenLimit : .invalidFormat) && verdict.passed == 0,
                        "Incomplete generation accepted.")
        }
        let calls = QualityReply(text: #"{"expression":"price"}"#, finish: "stop", calls: [["id": "unexpected"]])
        let callsVerdict = try await QualityCode.evaluate(calls, language: .swift)
        try require(callsVerdict.outcome == .invalidFormat, "Unexpected tool call accepted.")
        let rejected = try await QualityCode.evaluate(reply("open(1)"), language: .python)
        try require(rejected.outcome == .rejectedCode && rejected.passed == 0, "Rejected generation mislabeled as unavailable.")
    }

    private static func cancellation() async throws {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await QualityCode.evaluate(reply("price"), language: .swift)
        }
        do {
            _ = try await task.value
            throw QualityCodeCheckFailure(message: "Cancelled code exercise ran.")
        } catch is CancellationError {}
    }

    private static func runtimeProof() async throws {
        // These launch the actual trusted language tools, never a fake interpreter or shell.
        // Missing/broken tools fail this proof instead of silently turning it into a pass.
        for language in [QualityCode.Language.swift, .python] {
            let division = language == .swift ? "/" : "//"
            let correct = "price * (100 - min(100, max(0, discount))) \(division) 100"
            let good = try await QualityCode.evaluate(reply(correct), language: language)
            try require(good.outcome == .passed && good.passed == good.total && good.total > 0,
                        "\(language) execution: \(good.outcome.rawValue), \(good.passed)/\(good.total) cases.")
            // Division before multiplication loses cents: hidden rounding boundaries must catch it.
            let incorrect = "price \(division) 100 * (100 - min(100, max(0, discount)))"
            let wrong = try await QualityCode.evaluate(reply(incorrect), language: language)
            try require(wrong.outcome == .wrongAnswer && wrong.passed > 0 && wrong.passed < wrong.total && wrong.total == good.total,
                        "Partial boundary results were accepted or not counted.")
        }
    }
}

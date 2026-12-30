import Foundation

enum BenchmarkTrack: String {
    case quick, quality, retrieval, intelligence

    // Different protocol, work, grading or prompt bytes require different history keys.
    var version: Int {
        switch self {
        case .quick: return BenchmarkSuite.version
        case .quality: return 3
        case .retrieval: return 4
        case .intelligence: return 5
        }
    }
}

enum QualitySuite {
    /// Exact same invoice instruction as the quick suite, now grammar-constrained.
    /// Validate independently; a well-formed but incorrect value is still a failure.
    static func schemaControl(_ session: QualitySession) async throws -> QualityVerdict {
        let invoice = BenchmarkSuite.Workload.invoiceNL
        let schema: [String: Any] = ["type": "object", "additionalProperties": false,
            "properties": ["id": ["type": "string"], "aantal": ["type": "integer"], "totaal_cent": ["type": "integer"]],
            "required": ["id", "aantal", "totaal_cent"]]
        let answer = try await session.chat([["role": "user", "content": invoice.instruction]], schema: schema)
        guard answer.finish == "stop" else { return QualityVerdict(answer.finish == "length" ? .tokenLimit : .invalidFormat) }
        switch invoice.scoreText(answer.text) {
        case .passed: return QualityVerdict(.passed)
        case .wrongAnswer: return QualityVerdict(.wrongAnswer)
        default: return QualityVerdict(.invalidFormat)
        }
    }

    static func measure(plan: BenchmarkCommand.Plan, model: String, post: @escaping QualitySession.Post) async throws -> [QualityResult] {
        var results: [QualityResult] = []
        for round in 1...plan.rounds {
            func exercise(_ task: String, target: Int? = nil,
                          run: (QualitySession) async throws -> QualityVerdict) async throws {
                try Task.checkCancellation()
                let session = QualitySession(engine: plan.engine, model: model, settings: plan.settings, context: plan.context, post: post)
                let start = DispatchTime.now().uptimeNanoseconds
                let verdict: QualityVerdict
                do { verdict = try await run(session) }
                catch let error as RuntimeError { throw RuntimeError("\(task): \(error.message)") }
                try Task.checkCancellation()
                let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
                results.append(QualityResult(task: task, round: round, verdict: verdict, steps: session.steps,
                                             wallMS: ms, targetTokens: target))
            }
            switch plan.track {
            case .quality, .intelligence:
                if plan.track == .intelligence {
                    for question in IntelligenceSuite.Question.allCases {
                        try await exercise(question.rawValue) { session in
                            let reply = try await session.chat([["role": "user", "content": question.prompt]])
                            return question.evaluate(reply)
                        }
                    }
                } else {
                    try await exercise("invoiceSchema", run: schemaControl)
                    try await exercise("invoiceNL", run: QualityBusiness.invoice)
                    try await exercise("documentNL", run: QualityBusiness.document)
                }
                try await exercise("tools", run: QualityBusiness.agent)
                if plan.track == .quality { try await exercise("conversation", run: QualityConversation.run) }
                try await exercise("swift") { try await QualityCode.run(.swift, session: $0) }
                try await exercise("python") { try await QualityCode.run(.python, session: $0) }
            case .retrieval:
                for target in QualityRetrieval.targets {
                    try await exercise("retrieval\(target)", target: target) {
                        try await QualityRetrieval.run($0, target: target, round: round)
                    }
                }
            case .quick: throw RuntimeError("The quick suite uses streamed completions.")
            }
        }
        return results
    }
}

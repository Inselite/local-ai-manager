import Foundation

extension BenchmarkRecommendation {
    /// Never promote a single passing attempt over a failure at identical settings. A round
    /// contributes one time (sum of the requested tasks), not one vote per generated token.
    struct Evidence: Encodable {
        let rounds: Int
        let passed: Int
        let expected: Int
        let medianRoundMS: Double?
        let problems: [String]
        let suites: [Int]

        init(_ request: Request, runs: [BenchmarkRecord]) {
            suites = Set(runs.map { $0.conditions.suite }).sorted()
            var times: [Double] = []
            var failures = Set<String>()
            var completed = 0, count = 0
            let quick = request.workload.track == .quick
            for run in runs {
                let n = run.conditions.rounds
                guard (1...10).contains(n) else { failures.insert("Invalid round count."); continue }
                count += n
                if quick && request.tasks.contains("invoiceNL") {
                    let cold = run.samples.filter { $0.workload == .invoiceNL && $0.round == 0 }
                    if cold.count != 1 || !cold[0].correct || cold[0].outcome != .passed || cold[0].finishReason == "length" {
                        failures.insert("Missing or failed cold invoice control.")
                    }
                }
                for round in 1...n {
                    var total = 0.0, timed = 0
                    for task in request.tasks {
                        let ms: Double
                        let issue: String?
                        if quick {
                            let rows = run.samples.filter { $0.workload.rawValue == task && $0.round == round }
                            guard rows.count == 1 else { failures.insert("\(task): missing or duplicate sample."); continue }
                            let sample = rows[0]
                            ms = sample.elapsedMS
                            let ok = sample.correct && sample.outcome == .passed && sample.finishReason == "stop"
                            issue = ok ? nil : (sample.fencedPayloadCorrect == true ? "correct payload, invalid format" : "failed quick check")
                        } else {
                            let rows = run.quality?.filter { $0.task == task && $0.round == round } ?? []
                            guard rows.count == 1 else { failures.insert("\(task): missing or duplicate exercise."); continue }
                            let row = rows[0]
                            ms = row.wallMS
                            issue = Self.problem(row, context: request.context)
                        }
                        if let issue { failures.insert("\(task): \(issue).") }
                        else { completed += 1 }
                        guard ms > 0, ms.isFinite, (total + ms).isFinite else { failures.insert("\(task): invalid timing."); continue }
                        total += ms
                        timed += 1
                    }
                    if timed == request.tasks.count { times.append(total) }
                }
            }
            rounds = count
            passed = completed
            expected = count * request.tasks.count
            medianRoundMS = BenchmarkRecord.median(times)
            problems = failures.sorted()
        }

        private static func problem(_ row: QualityResult, context: Int) -> String? {
            let verdict = row.verdict
            guard verdict.outcome == .passed else {
                if verdict.outcome == .invalidFormat, verdict.alternateCorrect == true { return "correct answer, invalid format" }
                return verdict.outcome.rawValue
            }
            guard verdict.total > 0, verdict.passed == verdict.total else { return "incomplete checks" }
            switch row.task {
            case "tools":
                guard row.steps.count == 3 else { return "incomplete tool sequence" }
            case "conversation":
                guard row.steps.count == 5, (row.steps[3].cachedTokens ?? 0) > 0, row.steps[4].cachedTokens == 0 else {
                    return "missing cache control"
                }
            default:
                guard row.steps.count == 1 else { return "missing or duplicate response" }
                if row.task.hasPrefix("retrieval") {
                    guard row.targetTokens == context, row.steps[0].promptTokens == context, verdict.total == 3 else {
                        return "unverified retrieval length or incomplete checks"
                    }
                }
            }
            return nil
        }
    }
}

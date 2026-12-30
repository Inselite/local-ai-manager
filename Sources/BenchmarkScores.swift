import Foundation

/// Descriptive only. A correct payload with the wrong envelope is never
/// promoted to a strict success or used as evidence for automatic serving.
struct BenchmarkScores: Encodable {
    private(set) var correctContent = 0
    private(set) var validFormat = 0
    private(set) var wrongContent = 0
    private(set) var unverified = 0

    private mutating func add(passed: Bool, wrong: Bool, alternate: Bool?) {
        if passed || wrong { validFormat += 1 }
        if passed || alternate == true { correctContent += 1 }
        else if wrong || alternate == false { wrongContent += 1 }
        else { unverified += 1 }
    }

    init(quality: [QualityResult]) {
        for row in quality {
            let v = row.verdict
            add(passed: v.outcome == .passed, wrong: v.outcome == .wrongAnswer,
                alternate: v.outcome == .invalidFormat ? v.alternateCorrect : nil)
        }
    }

    init(warm: [BenchmarkSuite.Sample]) {
        for row in warm {
            let finished = row.finishReason == "stop"
            add(passed: finished && row.correct, wrong: finished && row.outcome == .wrongAnswer,
                alternate: finished && row.outcome == .invalidFormat && row.fencedPayloadCorrect == true ? true : nil)
        }
    }
}

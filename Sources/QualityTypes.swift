import Foundation

/// Only numeric observations and known labels enter history. Text, reasoning,
/// generated programs and tool arguments live for one exercise only.
struct QualityReply {
    let text: String
    let finish: String
    let calls: [[String: Any]]
}

struct QualityVerdict: Codable {
    enum Outcome: String, Codable {
        case passed, wrongAnswer, invalidFormat, tokenLimit, toolMismatch, rejectedCode, unavailable, countMismatch, inconsistent
    }
    let outcome: Outcome
    let passed: Int
    let total: Int
    let alternateCorrect: Bool?

    init(_ outcome: Outcome, passed: Int? = nil, total: Int = 1, alternateCorrect: Bool? = nil) {
        self.alternateCorrect = alternateCorrect
        self.outcome = outcome
        self.total = total
        self.passed = passed ?? (outcome == .passed ? total : 0)
    }
}

struct QualityStep: Codable {
    let elapsedMS: Double
    let promptTokens: Int
    let completionTokens: Int
    let cachedTokens: Int?
}

struct QualityResult: Codable {
    let task: String
    let round: Int
    let verdict: QualityVerdict
    let steps: [QualityStep]
    let wallMS: Double
    var targetTokens: Int?
}

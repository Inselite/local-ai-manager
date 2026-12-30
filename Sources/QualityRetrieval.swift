import Foundation

/// Deterministic synthetic records. Each answer is a lookup, not a number
/// encoded by a key. Sample near the beginning, middle and end of the ledger.
enum QualityRetrieval {
    static let targets = [8_192, 32_768, 65_536]
    private static let keys = ["early", "middle", "late"]
    private static let schema: [String: Any] = [
        "type": "object", "required": keys, "additionalProperties": false,
        "properties": Dictionary(uniqueKeysWithValues: keys.map { ($0, ["type": "string"]) })
    ]

    struct Ledger {
        let messages: [[String: Any]]
        let expected: [String: String]
    }

    static func ledger(rows: Int, padding: Int, seed: UInt64) -> Ledger {
        let positions = [rows / 10, rows / 2, rows * 9 / 10]
        var state = seed
        var text = "Dispatch ledger. Each record maps a shipment ID to a warehouse seal.\n"
        var expected: [String: String] = [:]
        text.reserveCapacity(rows * 32 + padding * 2)
        for row in 0..<rows {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let seal = String(10_000_000 + (state >> 24) % 90_000_000)
            text += "Shipment S\(10000 + row) | seal \(seal)\n"
            if let i = positions.firstIndex(of: row) { expected[keys[i]] = seal }
        }
        text += "End of records. Padding:" + String(repeating: " x", count: padding)
        text += "\nReturn the exact eight-digit seals as strings: early for S\(10000 + positions[0]), middle for S\(10000 + positions[1]), late for S\(10000 + positions[2])."
        return Ledger(messages: [["role": "user", "content": text]], expected: expected)
    }

    static func run(_ session: QualitySession, target: Int, round: Int) async throws -> QualityVerdict {
        let seed = UInt64(target + round)
        var rows = target / 14, padding = 0
        // Estimate record density, then solve the residual with short filler.
        // No estimated length is ever treated as a measured context hit.
        for _ in 0..<10 {
            let data = ledger(rows: rows, padding: padding, seed: seed)
            let count = try await session.count(data.messages, schema: schema)
            let remainder = target - count
            if remainder == 0 {
                let answer = try await session.chat(data.messages, schema: schema)
                guard session.steps.last?.promptTokens == target else { return QualityVerdict(.countMismatch, total: 3) }
                guard answer.finish != "length" else { return QualityVerdict(.tokenLimit, total: 3) }
                guard answer.finish == "stop", let actual = try? JSONDecoder().decode([String: String].self, from: Data(answer.text.utf8)),
                      actual.keys.sorted() == data.expected.keys.sorted() else { return QualityVerdict(.invalidFormat, total: 3) }
                let hits = keys.filter { actual[$0] == data.expected[$0] }.count
                return QualityVerdict(hits == 3 ? .passed : .wrongAnswer, passed: hits, total: 3)
            }
            if (0...512).contains(padding + remainder) {
                padding += remainder
            } else {
                rows = min(12_000, max(10, rows * (target - 128) / count))
                padding = 0
            }
        }
        return QualityVerdict(.countMismatch, total: 3)
    }
}

import Foundation

/// Compare the same final transcript with shared and fresh prefix namespaces.
/// Assess the decoded state rather than JSON field order or whitespace.
enum QualityConversation {
    private static let schema: [String: Any] = [
        "type": "object", "additionalProperties": false, "required": ["order", "units", "bin"],
        "properties": ["order": ["type": "string"], "units": ["type": "integer"], "bin": ["type": "string"]]
    ]

    static func run(_ session: QualitySession) async throws -> QualityVerdict {
        let shared = UUID().uuidString
        var messages: [[String: Any]] = [["role": "user", "content": "Track the latest confirmed dispatch. Return only JSON with order, units and bin on each turn. Ignore superseded quotes. Quote NL-12 for 40 units in B3 was cancelled. The confirmed order is NL-78 for 9 units, bin D7."]]
        let corrections = ["Move that order to A6 and add four units. Keep the original order ID.",
                           "Two units were returned. What is the updated dispatch? Do not change the bin."]
        var hits = 0
        for i in 0..<5 {
            try Task.checkCancellation()
            let answer = try await session.chat(messages, schema: schema, salt: i == 4 ? UUID().uuidString : shared)
            if answer.finish == "length" { return QualityVerdict(.tokenLimit, passed: hits, total: 5) }
            guard answer.finish == "stop", let fields = try? JSONSerialization.jsonObject(with: Data(answer.text.utf8)) as? [String: Any],
                  fields.count == 3, let order = fields["order"] as? String, let bin = fields["bin"] as? String,
                  let units = NativeStatus.bytes(fields["units"]) else { return QualityVerdict(.invalidFormat, passed: hits, total: 5) }
            let correct = order == "NL-78" && bin == (i == 0 ? "D7" : "A6") && units == [9, 13, 11, 11, 11][i]
            if correct { hits += 1 }
            if i < corrections.count {
                // Only a validated, bounded assistant turn can be fed back to the model.
                guard correct else { return QualityVerdict(.wrongAnswer, passed: hits, total: 5) }
                messages.append(["role": "assistant", "content": answer.text])
                messages.append(["role": "user", "content": corrections[i]])
            }
        }
        guard hits == 5 else { return QualityVerdict(hits > 2 ? .inconsistent : .wrongAnswer, passed: hits, total: 5) }
        guard let reused = session.steps[3].cachedTokens, reused > 0, session.steps[4].cachedTokens == 0 else {
            return QualityVerdict(.unavailable, passed: hits, total: 5)
        }
        return QualityVerdict(.passed, total: 5)
    }
}

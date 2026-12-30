import Foundation

/// Suite 5: independent, unconstrained answer tasks plus the same native tool
/// and bounded programming workflows as Quality. Never inspect a reasoning field.
enum IntelligenceSuite {
    enum Question: String, CaseIterable {
        case schedule, allocation, dispatchNL, returnsDE

        var prompt: String {
            switch self {
            case .schedule:
                return """
                Four deliveries 1, 2, 3, 4 occupy four consecutive slots, one each. Delivery 1 is immediately after 3.
                Delivery 4 is before 3. Delivery 2 is after 4 but not last. Give the delivery IDs from first to last.
                Return just a JSON array of four integers, without Markdown or explanation.
                """
            case .allocation:
                return """
                Pack exactly 83 units using full boxes of 9 or 4, with at least two boxes of each size.
                Minimize the number of boxes. Give the counts of 9-unit boxes and 4-unit boxes, in that order.
                Return just a JSON array of two integers, without Markdown or explanation.
                """
            case .dispatchNL:
                return """
                Er staan 48 fietsen klaar. De eerste vrachtwagen neemt er 17 mee. Van de overgebleven fietsen zijn er
                6 gereserveerd en die mogen niet mee. De tweede vrachtwagen neemt zoveel mogelijk van de rest mee,
                maar heeft slechts 21 plaatsen. Hoeveel fietsen gaan met de tweede wagen mee en hoeveel blijven er
                in totaal achter, inclusief de gereserveerde? Geef alleen een JSON-array met die twee gehele getallen in die volgorde.
                """
            case .returnsDE:
                return """
                Nur unbenutzte Geräte mit Beleg dürfen innerhalb von 14 Tagen zurückgegeben werden, Tag 14 zählt mit.
                Fall 18: Tag 7, benutzt, mit Beleg. Fall 34: Tag 14, unbenutzt, mit Beleg. Fall 25: Tag 2, unbenutzt,
                ohne Beleg. Fall 12: Tag 9, unbenutzt, mit Beleg. Fall 9: Tag 15, unbenutzt, mit Beleg.
                Gib nur die zulässigen Fallnummern in aufsteigender Reihenfolge als JSON-Array von ganzen Zahlen aus.
                """
            }
        }

        private var answer: [Int] {
            switch self {
            case .schedule: return [4, 2, 3, 1]
            case .allocation: return [7, 5]
            case .dispatchNL: return [21, 10]
            case .returnsDE: return [12, 34]
            }
        }

        func evaluate(_ reply: QualityReply) -> QualityVerdict {
            if QualityBusiness.isLengthStop(reply.finish) { return .init(.tokenLimit) }
            guard reply.finish == "stop", reply.calls.isEmpty, reply.text.utf8.count <= 2048 else { return .init(.invalidFormat) }
            let text = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
            func integers(_ raw: String) -> [Int]? {
                // JSONDecoder also accepts decimal and exponent spellings as Int.
                guard raw.utf8.allSatisfy({ (48...57).contains($0) || [9, 10, 13, 32, 44, 45, 91, 93].contains($0) }),
                      !raw.dropFirst().contains("[") else { return nil }
                return try? JSONDecoder().decode([Int].self, from: Data(raw.utf8))
            }
            if let values = integers(text) { return .init(values == answer ? .passed : .wrongAnswer) }

            // Accept only a complete, unambiguous alternate envelope as evidence
            // of content. No substring matching, prose, multiple blocks or retries.
            let payload: [Int]?
            let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            if lines.count >= 3, lines.last == "```", lines.first == "```json" || lines.first == "```" {
                payload = integers(lines.dropFirst().dropLast().joined(separator: "\n"))
            } else if !text.isEmpty, !text.contains("["), !text.contains("]") {
                payload = integers("[\(text)]")
            } else { payload = nil }
            return .init(.invalidFormat, alternateCorrect: payload.map { $0 == answer })
        }
    }

    static let reasoning = [Question.schedule.rawValue, Question.allocation.rawValue]
    static let languages = [Question.dispatchNL.rawValue, Question.returnsDE.rawValue]
    static let tasks = reasoning + languages + ["tools", "swift", "python"]
}

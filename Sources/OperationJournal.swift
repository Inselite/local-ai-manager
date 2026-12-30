import Foundation

/// Crash recovery is informational. Never serialize launch arguments, credentials,
/// model paths, or commands to replay when the app starts again.
struct OperationJournal {
    let file: URL
    private(set) var pending: [String] = []

    init(file: URL) { self.file = file }

    mutating func recover() throws -> [String] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        let previous = try JSONDecoder().decode([String].self, from: Data(contentsOf: file))
        try FileManager.default.removeItem(at: file)
        return previous
    }

    mutating func record(_ labels: [String]) throws {
        let next = labels.sorted()
        guard pending != next else { return }
        if next.isEmpty {
            try FileManager.default.removeItem(at: file)
        } else {
            try JSONEncoder().encode(next).write(to: file, options: .atomic)
        }
        pending = next
    }
}

extension PanelModel {
    var operationLabels: [String] {
        var labels = jobs.running.map { "\($0.target.rawValue) model operation" }
        if deleting { labels.append("model removal") }
        if !pendingLoads.isEmpty { labels.append("Ollama model change") }
        if pendingSplashStart != nil { labels.append("saved server start") }
        for job in engineJobs.values where !job.failed { labels.append("\(job.action) \(job.kind.rawValue)") }
        return labels
    }
}

import Foundation

enum AgentPreset: String, Codable, CaseIterable, Sendable {
    case performance, memory, quality, custom

    var title: String {
        switch self {
        case .performance: return "Best Performance"
        case .memory: return "Memory Saver"
        case .quality: return "Best Quality"
        case .custom: return "Custom"
        }
    }
}

/// Store the objective rather than locking automatic choices to yesterday’s winner.
struct AgentChoice: Codable, Equatable, Sendable {
    var preset: AgentPreset = .performance
    var custom: AgentTuning?
    var thinking: BenchmarkSuite.Thinking?

    private static let file = URL(fileURLWithPath: AppPaths.stateDir).appendingPathComponent("agents/presets.json")

    static func read() throws -> [String: Self] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [:] }
        return try JSONDecoder().decode([String: Self].self, from: Data(contentsOf: file))
    }

    func save(key: String) throws {
        var choices = try Self.read()
        guard choices[key] ?? Self() != self else { return }
        choices[key] = self == Self() ? nil : self
        try BenchmarkHistory.encode(choices).write(to: Self.file, options: .atomic)
    }
}

/// No executable, model path or free-form launch arguments can be persisted.
struct AgentTuning: Codable, Equatable, Sendable {
    var engine: RuntimeID
    var context: Int
    var memory: BenchmarkMemoryMode = .standard
    var expertMiB = BenchmarkMemoryPlan.defaultExpertMiB
    var thinking: BenchmarkSuite.Thinking = .off
    var loop: ModelEnhancement.Loop = .off
    var kv: ModelEnhancement.KV = .auto
    var speculation: ModelEnhancement.Speculation = .off
    var doryLoops: Int?

    var summary: String {
        var fields = [memory == .streamed ? "Streamed · \(expertMiB) MiB" : memory.rawValue.capitalized]
        if let passes = doryLoops { fields.append("\(passes)× Dory") }
        if loop != .off { fields.append("\(loop.title) loop") }
        if speculation != .off { fields.append(speculation.title) }
        fields.append(kv == .auto ? "Auto KV" : "\(kv.title) KV")
        return fields.joined(separator: " · ")
    }
}

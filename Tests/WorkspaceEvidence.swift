import Foundation

/// Deterministic preview data in the regression runner's temporary home only.
enum WorkspaceEvidence {
    static func make(history: BenchmarkHistory) throws -> BenchmarkRecommendation.Report {
        let system = BenchmarkResources(physicalBytes: 64 << 30, reclaimableEstimate: 32 << 30, swapBytes: 0, pressure: 1, thermal: 0)
        let metadata = BenchmarkMetadata(family: "Orchard 27B Instruct", architecture: .dense, variant: .unspecified,
                                         quantization: "Q4_K_M", weightBytes: 15 << 30, contextLimit: 32768, layers: 32, kvHeads: 4, headDimension: 128)
        let sha = String(repeating: "ab38cdae", count: 8)
        let condition = BenchmarkRecord.Conditions(suite: BenchmarkTrack.quality.version, modelSHA256: sha, draftSHA256: nil,
            variant: metadata.variant, context: 4096, rounds: 1, machine: "Preview Mac", physicalBytes: system.physicalBytes, os: "macOS",
            settings: .init(maxTokens: 1024))
        let request = try BenchmarkRecommendation.Request("general")
        let tests = request.tasks.enumerated().map { index, task in
            let duration = Double([820, 3050, 1870, 3010, 1850, 2420, 1160][index])
            let count = task == "conversation" ? 5 : task == "tools" ? 3 : 1
            let steps = (0..<count).map { n in
                QualityStep(elapsedMS: duration / Double(count), promptTokens: 240, completionTokens: 72, cachedTokens: n == 3 ? 40 : 0)
            }
            return QualityResult(task: task, round: 1, verdict: QualityVerdict(.passed), steps: steps, wallMS: duration)
        }
        func result(_ version: String, multiplier: Double) -> BenchmarkRecord {
            let samples = tests.map { QualityResult(task: $0.task, round: 1, verdict: $0.verdict, steps: $0.steps, wallMS: $0.wallMS * multiplier) }
            return BenchmarkRecord(date: Date().addingTimeInterval(-7200 * multiplier), conditions: condition, engine: .llamaCPP,
                                   serverVersion: version, metadata: metadata, memory: .init(estimatedBytes: 18 << 30, assumptions: []),
                                   before: system, after: system, reportedMemoryBytes: nil, readyMS: 4700, samples: [], quality: samples)
        }
        let runs = [result("b13753", multiplier: 1), result("b13368", multiplier: 1.2)]
        try FileManager.default.createDirectory(at: history.directory, withIntermediateDirectories: true)
        try BenchmarkHistory.encode(runs).write(to: history.directory.appendingPathComponent("benchmarks-v1.json"))
        var inventory = BenchmarkInventory()
        let selection = BenchmarkModel(source: history.directory, label: "Orchard-27B-Instruct:Q4_K_M", expectedSHA: sha, directory: false)
        inventory.models[sha] = [.init(selection: selection, metadata: metadata)]
        inventory.runtimes[.standard(.llamaCPP)] = .init(version: "b13753")
        return try BenchmarkRecommendation.rank(request, records: runs, inventory: inventory, system: system, machine: condition.machine, os: condition.os)
    }
}

import Foundation
import Darwin

struct BenchmarkRecord: Codable {
    struct Conditions: Hashable, Codable {
        let suite: Int
        let modelSHA256: String
        let draftSHA256: String?
        let variant: BenchmarkVariant
        let context: Int
        let rounds: Int
        let machine: String
        let physicalBytes: UInt64
        let os: String
        // nil is the original engine-default policy, including existing v1 records.
        var memoryMode: BenchmarkMemoryMode?
        var expertCacheMiB: Int?
        var settings: BenchmarkSuite.Settings? // absent in v1, never merge with the corrected template
        var loopOverride: Int? // nil uses the checkpoint's own recurrence and cache mode
    }

    let date: Date
    let conditions: Conditions
    let engine: RuntimeID
    let serverVersion: String?
    let metadata: BenchmarkMetadata
    let memory: BenchmarkMemory
    let before: BenchmarkResources
    let after: BenchmarkResources
    let reportedMemoryBytes: UInt64?
    let readyMS: Double
    let samples: [BenchmarkSuite.Sample]
    // Cumulative counters at readiness, then once after each response. Missing on other engines.
    var splashCounters: [SplashCounters]?
    var quality: [QualityResult]?
    // Native build strings need not match package versions. Never record the executable path.
    var executableSHA256: String?
    // Largest readiness/response RSS sample of the owned server process alone.
    // Not a peak footprint or a total for other processes in its group.
    var sampledResidentBytes: UInt64?

    var observedBytes: UInt64? {
        let largest = max(reportedMemoryBytes ?? 0, sampledResidentBytes ?? 0, splashCounters?.compactMap(\.peakBytes).max() ?? 0)
        return largest > 0 ? largest : nil
    }

    struct SplashCounters: Codable {
        let currentBytes: UInt64?
        let peakBytes: UInt64?
        let expertCapBytes: UInt64?
        let weightsReadBytes: UInt64?
        let reusedTokens: UInt64?
        let decodeTokens: UInt64?
        let decodeMS: Double?
    }

    struct Summary: Encodable {
        let date: Date
        let engine: RuntimeID
        let serverVersion: String?
        let coldFirstTextMS: Double?
        let coldAnswerMS: Double?
        let correct: Int
        let attempted: Int
        let medianFirstTextMS: Double?
        let medianAnswerMS: Double?
        let medianCorrectMS: Double?
        let outputTokensPerWallSecond: Double?
        let serverDecodeTokensPerSecond: Double?
        let byTask: [String: TaskScore]
        let limited: Int
        let coldCorrect: Bool?
        let matchingColdRepeats: Int
        let scores: BenchmarkScores
        let observedBytes: UInt64?
    }

    struct TaskScore: Encodable {
        let correct: Int
        let attempted: Int
        let medianMS: Double?
    }

    var summary: Summary {
        if let quality {
            let passed = quality.filter { $0.verdict.outcome == .passed }
            let tasks = Dictionary(grouping: quality, by: \.task).mapValues { rows in
                TaskScore(correct: rows.filter { $0.verdict.outcome == .passed }.count, attempted: rows.count,
                          medianMS: Self.median(rows.map(\.wallMS)))
            }
            // A workflow may involve multiple requests and local work. Do not
            // invent first-token or decode timings from a nonstreaming response.
            return Summary(date: date, engine: engine, serverVersion: serverVersion,
                           coldFirstTextMS: nil, coldAnswerMS: nil, correct: passed.count, attempted: quality.count,
                           medianFirstTextMS: nil, medianAnswerMS: Self.median(quality.map(\.wallMS)),
                           medianCorrectMS: Self.median(passed.map(\.wallMS)), outputTokensPerWallSecond: nil,
                           serverDecodeTokensPerSecond: nil, byTask: tasks,
                           limited: quality.filter { $0.verdict.outcome == .tokenLimit }.count, coldCorrect: nil, matchingColdRepeats: 0,
                           scores: .init(quality: quality), observedBytes: observedBytes)
        }
        let cold = samples.first { $0.round == 0 }
        let warm = samples.filter { $0.round > 0 }
        let correct = warm.filter(\.correct)
        let tasks = Dictionary(grouping: warm, by: { $0.workload.rawValue }).mapValues {
            TaskScore(correct: $0.filter(\.correct).count, attempted: $0.count, medianMS: Self.median($0.map(\.elapsedMS)))
        }
        let tokens = warm.compactMap(\.generatedTokens)
        func rate(_ durations: [Double]) -> Double? {
            let ms = durations.reduce(0, +)
            guard tokens.count == warm.count, durations.count == warm.count, ms > 0 else { return nil }
            return tokens.reduce(0.0) { $0 + Double($1) } * 1000 / ms
        }
        return Summary(date: date, engine: engine, serverVersion: serverVersion,
                       coldFirstTextMS: cold.map { readyMS + $0.firstTokenMS }, coldAnswerMS: cold.map { readyMS + $0.elapsedMS },
                       correct: correct.count, attempted: warm.count,
                       medianFirstTextMS: Self.median(warm.map(\.firstTokenMS)), medianAnswerMS: Self.median(warm.map(\.elapsedMS)),
                       medianCorrectMS: Self.median(correct.map(\.elapsedMS)), outputTokensPerWallSecond: rate(warm.map(\.elapsedMS)),
                       serverDecodeTokensPerSecond: rate(warm.compactMap(\.serverDecodeMS)), byTask: tasks,
                       limited: warm.filter { $0.finishReason == "length" }.count, coldCorrect: cold?.correct,
                       matchingColdRepeats: warm.filter { $0.matchesColdText == true }.count,
                       scores: .init(warm: warm), observedBytes: observedBytes)
    }

    static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted(), i = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[i - 1] + sorted[i]) / 2 : sorted[i]
    }
}

struct BenchmarkHistory {
    let directory: URL
    private var file: URL { directory.appendingPathComponent("benchmarks-v1.json") }

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    func read() throws -> [BenchmarkRecord] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            let values = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values.isRegularFile == true, (values.fileSize ?? Int.max) <= 16 << 20 else {
                throw RuntimeError("Check the local benchmark history file. It was not modified.")
            }
            return try decoder.decode([BenchmarkRecord].self, from: Data(contentsOf: file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
    }

    /// Serialize the heavy work too, not just writes. A second benchmark must
    /// never slip through a headroom check while the first is still loading.
    func claim() throws -> FileHandle {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lock = open(directory.appendingPathComponent("benchmark.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw RuntimeError("Can’t open the benchmark lock.") }
        let handle = FileHandle(fileDescriptor: lock, closeOnDealloc: true)
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw RuntimeError("A model session, benchmark or runtime change is already in progress.") }
        return handle
    }

    func exclusive<T>(_ work: () async throws -> T) async throws -> T {
        let handle = try claim()
        defer { try? handle.close() }
        return try await work()
    }

    func record(_ run: () async throws -> BenchmarkRecord) async throws -> BenchmarkRecord {
        try await exclusive {
            let previous = try read()
            let result = try await run()
            try Task.checkCancellation()
            let data = try Self.encode([result] + previous.prefix(99))
            guard data.count <= 16 << 20 else { throw RuntimeError("Benchmark history is too large to save.") }
            try data.write(to: file, options: .atomic)
            return result
        }
    }

    struct Comparison: Encodable {
        let conditions: BenchmarkRecord.Conditions
        let runs: [BenchmarkRecord.Summary]
    }

    func comparisons() throws -> [Comparison] {
        Dictionary(grouping: try read(), by: \.conditions).map { Comparison(conditions: $0.key, runs: $0.value.map(\.summary)) }
            .sorted { ($0.runs.first?.date ?? .distantPast) > ($1.runs.first?.date ?? .distantPast) }
    }
}

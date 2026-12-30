import Foundation

/// Opt-in diagnostics for one explicitly selected local HTTP server. No discovery,
/// generation, loading or process control. Results omit endpoints and model IDs.
enum RuntimeQualification {
    struct Report: Encodable {
        let engine: RuntimeID
        let serverVersion: String?
        let health: RuntimeHealth
        let modelCount: Int
        let reportedLoadedCount: Int
        let memoryBytes: UInt64?
        let successfulSamples: Int
        let requestedSamples: Int
        let firstMS: Double
        let medianMS: Double?
        let p95MS: Double?
        let error: String?
    }

    static func measure(_ profile: RuntimeProfile, samples: Int, client: RuntimeClient) async throws -> Report {
        guard (1...30).contains(samples), profile.isLocal else {
            throw RuntimeError("Choose one local server and between 1 and 30 samples.")
        }
        var durations: [Double] = []
        var observation = RuntimeObservation(health: .offline)
        var firstMS = 0.0
        for index in 0..<samples {
            let start = DispatchTime.now().uptimeNanoseconds
            observation = await client.observe(profile)
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            if index == 0 { firstMS = elapsed }
            guard observation.health == .ready else { break }
            durations.append(elapsed)
        }
        durations.sort()
        let count = durations.count
        let median = count == 0 ? nil : (durations[(count - 1) / 2] + durations[count / 2]) / 2
        let p95 = count == 0 ? nil : durations[(95 * count + 99) / 100 - 1]
        // Version lookup is deliberately outside the measured status operation.
        let version = profile.engine == .ollama && observation.health == .ready
            ? await client.ollamaVersion(profile) : nil
        return Report(engine: profile.engine, serverVersion: version, health: observation.health,
                      modelCount: observation.models.count, reportedLoadedCount: observation.loaded.count,
                      memoryBytes: observation.memoryBytes, successfulSamples: count, requestedSamples: samples,
                      firstMS: firstMS, medianMS: median, p95MS: p95,
                      error: observation.health == .ready ? nil : observation.message)
    }

    static func run(_ args: [String]) async throws -> Bool {
        guard (2...3).contains(args.count), let engine = RuntimeID(rawValue: args[0]),
              let port = Int(args[1]), (1...65535).contains(port),
              let url = URL(string: "http://127.0.0.1:\(port)"),
              let samples = args.count == 3 ? Int(args[2]) : 1 else {
            throw RuntimeError("Usage: --qualify ENGINE PORT [SAMPLES]")
        }
        let profile = RuntimeProfile(id: "qualification", engine: engine, endpoint: url)
        let report = try await measure(profile, samples: samples, client: RuntimeClient())
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        print(String(decoding: try encoder.encode(report), as: UTF8.self))
        return report.successfulSamples == samples
    }
}

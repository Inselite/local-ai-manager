import Foundation
import CryptoKit

/// A deliberately separate chat-template track. These observations are never
/// BenchmarkRecords and therefore cannot become private-launcher recommendations.
enum ExternalBenchmarks {
    static let filename = "external-benchmarks-v1.json"
    static let chatTemplateVersion = 1
    private static let maximumHistoryBytes = 1 << 20
    private static let maximumResponseBytes = 2 << 20
    private static let engines: Set<RuntimeID> = [.basalt, .strata, .omlx, .mlxServe]
    private static let usage = "Usage: --benchmark external history | run ENGINE PORT MODEL [--rounds 1-10]. Run sends synthetic chat requests to an existing loopback service and may cause that server to load the selected model."

    struct Sample: Codable, Sendable {
        let workload: BenchmarkSuite.Workload
        let round: Int
        let verdict: BenchmarkSuite.Outcome
        let elapsedMS: Double
        let promptTokens: Int?
        let generatedTokens: Int?
    }

    struct Record: Codable, Sendable {
        let timestamp: Double
        let engine: RuntimeID
        // This hashes the literal server ID, not model weights or a local path.
        let modelIDSHA256: String
        let suiteVersion: Int
        let chatTemplateVersion: Int
        let serverVersion: String?
        let rounds: Int
        let qualificationMS: Double
        let samples: [Sample]
    }

    struct Plan: Sendable {
        let profile: RuntimeProfile
        let model: String
        let rounds: Int

        init(_ args: [String]) throws {
            guard args.count == 4 || args.count == 6, args.first == "run",
                  let engine = RuntimeID(rawValue: args[1]), engines.contains(engine),
                  let port = Int(args[2]), (1...65535).contains(port),
                  let endpoint = URL(string: "http://127.0.0.1:\(port)"),
                  !args[3].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  args[3].utf8.count <= 4096,
                  args[3].rangeOfCharacter(from: .controlCharacters) == nil else {
                throw RuntimeError(usage)
            }
            let rounds: Int
            if args.count == 6 {
                guard args[4] == "--rounds", let value = Int(args[5]), (1...10).contains(value) else {
                    throw RuntimeError(usage)
                }
                rounds = value
            } else { rounds = 1 }
            profile = RuntimeProfile(id: "external-benchmark", engine: engine, endpoint: endpoint)
            model = args[3]
            self.rounds = rounds
        }
    }

    static func execute(_ args: [String], history: BenchmarkHistory) async throws -> Data {
        try await execute(args, history: history, transport: RuntimeURLSessionTransport(), resources: BenchmarkResources.sample)
    }

    // Injection is limited to transport and system observations; fixtures never
    // launch a service or depend on the machine's current memory pressure.
    static func execute(_ args: [String], history: BenchmarkHistory,
                        transport: any RuntimeHTTPTransport,
                        resources: @escaping @Sendable () throws -> BenchmarkResources) async throws -> Data {
        if args == ["history"] { return try BenchmarkHistory.encode(read(history)) }
        let plan = try Plan(args)
        return try await history.exclusive {
            try Task.checkCancellation()
            let previous = try read(history)
            let before = try resources()
            try before.check()
            let result = try await BenchmarkCommand.guarded(baseline: before.swapBytes, resources: resources) {
                try await measure(plan, transport: transport, resources: resources, baseline: before.swapBytes)
            }
            try Task.checkCancellation()
            try resources().check(baseline: before.swapBytes)
            let data = try BenchmarkHistory.encode([result] + previous.prefix(99))
            guard data.count <= maximumHistoryBytes else { throw RuntimeError("External benchmark history is too large to save.") }
            try data.write(to: history.directory.appendingPathComponent(filename), options: .atomic)
            return try BenchmarkHistory.encode(result)
        }
    }

    static func accepts(_ observation: RuntimeObservation, profile: RuntimeProfile, model: String) -> Bool {
        guard engines.contains(profile.engine),
              profile.endpoint.absoluteString == "http://127.0.0.1:\(profile.port)",
              observation.health == .ready else { return false }
        switch profile.engine {
        case .basalt, .strata: return observation.loaded.contains(model)
        case .omlx, .mlxServe: return observation.models.contains(model)
        default: return false
        }
    }

    private static func measure(_ plan: Plan, transport: any RuntimeHTTPTransport,
                                resources: @escaping @Sendable () throws -> BenchmarkResources,
                                baseline: UInt64) async throws -> Record {
        let client = RuntimeClient(transport: transport)
        try Task.checkCancellation()
        let qualification = try await RuntimeQualification.measure(plan.profile, samples: 1, client: client)
        try Task.checkCancellation()
        guard qualification.successfulSamples == 1, qualification.health == .ready else {
            throw RuntimeError("The external server did not pass runtime qualification. Check it using its own controls.")
        }
        func checkModel() async throws {
            try Task.checkCancellation()
            let observation = await client.observe(plan.profile)
            try Task.checkCancellation()
            guard accepts(observation, profile: plan.profile, model: plan.model) else {
                throw RuntimeError("The external server is not reporting the exact requested model as ready. Basalt and Strata must explicitly report it loaded; oMLX and MLX-Serve must advertise it.")
            }
        }
        var samples: [Sample] = []
        samples.reserveCapacity(plan.rounds * BenchmarkSuite.Workload.allCases.count)
        for round in 1...plan.rounds {
            for workload in BenchmarkSuite.Workload.allCases {
                try resources().check(baseline: baseline)
                try await checkModel()
                try Task.checkCancellation()
                let sample = try await request(plan, workload: workload, round: round, transport: transport)
                try Task.checkCancellation()
                try resources().check(baseline: baseline)
                try await checkModel()
                samples.append(sample)
            }
        }
        return Record(timestamp: Date().timeIntervalSince1970, engine: plan.profile.engine,
                      modelIDSHA256: BenchmarkModel.hex(SHA256.hash(data: Data(plan.model.utf8))),
                      suiteVersion: BenchmarkSuite.version, chatTemplateVersion: chatTemplateVersion,
                      serverVersion: safeVersion(qualification.serverVersion), rounds: plan.rounds,
                      qualificationMS: qualification.firstMS, samples: samples)
    }

    private static func request(_ plan: Plan, workload: BenchmarkSuite.Workload, round: Int,
                                transport: any RuntimeHTTPTransport) async throws -> Sample {
        // The literal model ID is JSON data only. It never becomes a path, URL,
        // command, inferred repository name or load/download target.
        let url = plan.profile.endpoint.appendingPathComponent("v1/chat/completions")
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 120)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": plan.model, "messages": [["role": "user", "content": workload.instruction]],
            "stream": false, "temperature": 0, "max_tokens": 512
        ])
        let start = DispatchTime.now().uptimeNanoseconds
        let response: RuntimeHTTPResponse
        do { response = try await transport.send(request, maximumResponseBytes: maximumResponseBytes) }
        catch {
            try Task.checkCancellation()
            throw RuntimeError("External chat request failed; it was not retried. Check the service using its own controls.")
        }
        try Task.checkCancellation()
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        guard boundedMS(elapsed), response.data.count <= maximumResponseBytes,
              response.response.url == url, (200...299).contains(response.response.statusCode) else {
            throw RuntimeError("External chat request was rejected or redirected; it was not retried.")
        }
        let mime = response.response.value(forHTTPHeaderField: "Content-Type")?
            .split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        guard mime == "application/json" || (mime.hasPrefix("application/") && mime.hasSuffix("+json")),
              let object = try? JSONSerialization.jsonObject(with: response.data) as? [String: Any],
              object["error"] == nil,
              object["model"] == nil || object["model"] as? String == plan.model,
              let choices = object["choices"] as? [[String: Any]], choices.count == 1,
              let message = choices[0]["message"] as? [String: Any], message["role"] as? String == "assistant",
              message["tool_calls"] == nil || message["tool_calls"] is NSNull,
              let finish = choices[0]["finish_reason"] as? String,
              message["content"] == nil || message["content"] is NSNull || message["content"] is String else {
            throw RuntimeError("External chat response did not match the expected protocol; it was not retried.")
        }
        var promptTokens: Int?, generatedTokens: Int?
        if let usage = object["usage"], !(usage is NSNull) {
            guard let usage = usage as? [String: Any] else { throw RuntimeError("Invalid external token counts.") }
            promptTokens = try tokenCount(usage["prompt_tokens"], maximum: 1_048_576)
            generatedTokens = try tokenCount(usage["completion_tokens"], maximum: 512)
        }
        let reply = BenchmarkReply(text: message["content"] as? String ?? "", promptTokens: promptTokens,
                                   generatedTokens: generatedTokens, firstTokenMS: 0, elapsedMS: elapsed,
                                   finishReason: finish, finalChannelOnly: true)
        // Only assistant content is scored: never reasoning, tool calls, Markdown
        // extraction, or an answer manufactured from the advertised model name.
        let outcome = workload.score(reply)
        return Sample(workload: workload, round: round, verdict: outcome, elapsedMS: elapsed,
                      promptTokens: promptTokens, generatedTokens: generatedTokens)
    }

    private static func tokenCount(_ value: Any?, maximum: Int) throws -> Int? {
        guard let value else { return nil }
        guard let number = NativeStatus.bytes(value), number <= UInt64(maximum) else {
            throw RuntimeError("External token counts exceed the benchmark budget or are invalid.")
        }
        return Int(number)
    }

    private static func boundedMS(_ value: Double) -> Bool { value.isFinite && (0...300_000).contains(value) }

    private static func safeVersion(_ value: String?) -> String? {
        guard let value, value.range(of: #"^[0-9][0-9A-Za-z.+-]{0,63}$"#, options: .regularExpression) != nil else { return nil }
        return value
    }

    private static func read(_ history: BenchmarkHistory) throws -> [Record] {
        let file = history.directory.appendingPathComponent(filename)
        do {
            let info = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true,
                  (info.fileSize ?? Int.max) <= maximumHistoryBytes else { throw RuntimeError("Invalid external benchmark history.") }
            let records = try JSONDecoder().decode([Record].self, from: Data(contentsOf: file))
            guard records.count <= 100, records.allSatisfy(valid) else { throw RuntimeError("Invalid external benchmark history.") }
            return records
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
        catch { throw RuntimeError("Check the external benchmark history file. It was not modified.") }
    }

    private static func valid(_ record: Record) -> Bool {
        guard record.timestamp.isFinite, (0...32_503_680_000).contains(record.timestamp), engines.contains(record.engine),
              record.modelIDSHA256.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression) != nil,
              (1...1_000_000).contains(record.suiteVersion), record.chatTemplateVersion == chatTemplateVersion,
              record.serverVersion == nil || safeVersion(record.serverVersion) == record.serverVersion,
              (1...10).contains(record.rounds), boundedMS(record.qualificationMS),
              record.samples.count == record.rounds * BenchmarkSuite.Workload.allCases.count else { return false }
        for (index, sample) in record.samples.enumerated() {
            guard sample.workload == BenchmarkSuite.Workload.allCases[index % BenchmarkSuite.Workload.allCases.count],
                  sample.round == index / BenchmarkSuite.Workload.allCases.count + 1,
                  boundedMS(sample.elapsedMS),
                  sample.promptTokens.map({ (0...1_048_576).contains($0) }) ?? true,
                  sample.generatedTokens.map({ (0...512).contains($0) }) ?? true else { return false }
        }
        return true
    }
}

import Foundation

private struct ExternalBenchmarkCheckFailure: Error {
    let message: String
}

private final class ExternalBenchmarkResourceFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var elevated = false

    func elevate() {
        lock.lock()
        elevated = true
        lock.unlock()
    }

    func sample() throws -> BenchmarkResources {
        lock.lock()
        let pressure: Int32 = elevated ? 2 : 1
        lock.unlock()
        return BenchmarkResources(physicalBytes: 32 << 30, reclaimableEstimate: 24 << 30,
                                  swapBytes: 0, pressure: pressure, thermal: 0)
    }
}

private actor ExternalBenchmarkFixture: RuntimeHTTPTransport {
    let engine: RuntimeID
    let model: String
    let loaded: String?
    let answers: [String]
    let finishes: [String]
    let status: Int
    let redirect: Bool
    let stall: Bool
    let pressure: ExternalBenchmarkResourceFixture?
    private var posts = 0
    private var calls = 0
    private var waiter: CheckedContinuation<Void, Never>?

    init(engine: RuntimeID = .omlx, model: String = "org/fixture", loaded: String? = "org/fixture",
         answers: [String] = [#"{"id":"AB-708","aantal":3,"totaal_cent":4182}"#, "50",
                              "[4,11,3,12,8,1,2,4]", "DS,AP", "[1854,1271,1353]"],
         finishes: [String] = Array(repeating: "stop", count: 5), status: Int = 200,
         redirect: Bool = false, stall: Bool = false, pressure: ExternalBenchmarkResourceFixture? = nil) {
        self.engine = engine
        self.model = model
        self.loaded = loaded
        self.answers = answers
        self.finishes = finishes
        self.status = status
        self.redirect = redirect
        self.stall = stall
        self.pressure = pressure
    }

    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> RuntimeHTTPResponse {
        calls += 1
        guard let url = request.url, url.scheme == "http", url.host == "127.0.0.1", url.port == 12345,
              request.value(forHTTPHeaderField: "Authorization") == nil,
              request.value(forHTTPHeaderField: "Cookie") == nil, !request.httpShouldHandleCookies,
              maximumResponseBytes == 2 << 20 else {
            throw ExternalBenchmarkCheckFailure(message: "External request escaped the literal loopback/no-auth policy")
        }
        let object: [String: Any]
        if request.httpMethod == "POST" {
            guard url.path == "/v1/chat/completions", request.timeoutInterval == 120,
                  let body = request.httpBody,
                  let payload = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                  payload["model"] as? String == model, payload["stream"] as? Bool == false,
                  payload["max_tokens"] as? Int == 512,
                  let messages = payload["messages"] as? [[String: String]], messages.count == 1,
                  messages[0]["role"] == "user",
                  messages[0]["content"] == BenchmarkSuite.Workload.allCases[posts % 5].instruction,
                  payload.count == 5 else {
                throw ExternalBenchmarkCheckFailure(message: "External request changed the literal ID, instruction or generation budget")
            }
            let index = posts % answers.count
            posts += 1
            waiter?.resume()
            waiter = nil
            pressure?.elevate()
            if stall { try await Task.sleep(for: .seconds(60)) }
            object = ["model": model,
                      "choices": [["message": ["role": "assistant", "content": answers[index],
                                                 "reasoning_content": "SECRET_REASONING must never be scored or persisted"],
                                   "finish_reason": finishes[index]]],
                      "usage": ["prompt_tokens": 100, "completion_tokens": 20],
                      "error_detail": "SECRET_SERVICE_DETAIL"]
        } else {
            guard request.httpMethod == "GET" else {
                throw ExternalBenchmarkCheckFailure(message: "External benchmark attempted a mutation")
            }
            switch (engine, url.path) {
            case (.strata, "/v1/telemetry"):
                object = ["schema_version": 1, "model": ["id": loaded ?? model, "loaded": loaded != nil],
                          "instance": ["state": "ready"]]
            case (.basalt, "/v1/models"):
                object = ["object": "list", "data": [["id": model, "display_name": model,
                                                         "owned_by": "basalt", "object": "model"]]]
            case (.basalt, "/v1/models/current"):
                object = ["id": loaded ?? model, "display_name": loaded ?? model, "owned_by": "basalt",
                          "object": "model", "is_ready": loaded != nil, "status": loaded == nil ? "loading" : "ready"]
            case (.omlx, "/v1/models"), (.mlxServe, "/v1/models"):
                object = ["object": "list", "data": [["id": model, "object": "model"]]]
            default:
                throw ExternalBenchmarkCheckFailure(message: "External benchmark touched an unsupported endpoint")
            }
        }
        let response = HTTPURLResponse(url: redirect && request.httpMethod == "POST"
                                       ? URL(string: "http://example.invalid/secret")! : url,
                                       statusCode: request.httpMethod == "POST" ? status : 200,
                                       httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        return RuntimeHTTPResponse(data: try JSONSerialization.data(withJSONObject: object), response: response)
    }

    func counts() -> (posts: Int, calls: Int) { (posts, calls) }

    func waitForPost() async {
        if posts > 0 { return }
        await withCheckedContinuation { waiter = $0 }
    }
}

struct ExternalBenchmarkChecks {
    static func run(home: String) async throws {
        let root = URL(fileURLWithPath: home).appendingPathComponent("external-benchmark-checks-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try argumentAndResidencyGuards()
        let record = try await strictScoringAndPrivacy(root.appendingPathComponent("scoring"))
        try await missingLoadedModelsNeverGenerate(root)
        try await failuresNeverRetry(root)
        try await corruptionIsPreserved(root.appendingPathComponent("corrupt"), record: record)
        try await boundedSeparateHistory(root.appendingPathComponent("retention"), record: record)
        try await cancellationStopsInference(root.appendingPathComponent("cancel"))
        try await resourceGuards(root)
    }

    private static func argumentAndResidencyGuards() throws {
        for args in [[String](), ["history", "extra"], ["run", "ollama", "12345", "org/fixture"],
                     ["run", "strata", "http://remote.invalid", "org/fixture"],
                     ["run", "omlx", "0", "org/fixture"], ["run", "omlx", "65536", "org/fixture"],
                     ["run", "omlx", "12345", ""], ["run", "omlx", "12345", "bad\nID"],
                     ["run", "omlx", "12345", "org/fixture", "--rounds", "0"],
                     ["run", "omlx", "12345", "org/fixture", "--rounds", "11"],
                     ["run", "omlx", "12345", "org/fixture", "--load", "1"]] {
            try rejects { _ = try ExternalBenchmarks.Plan(args) }
        }
        for engine in [RuntimeID.basalt, .strata, .omlx, .mlxServe] {
            let profile = RuntimeProfile(id: "fixture", engine: engine, endpoint: URL(string: "http://127.0.0.1:12345")!)
            let advertised = RuntimeObservation(health: .ready, models: ["org/fixture"])
            try require(ExternalBenchmarks.accepts(advertised, profile: profile, model: "org/fixture")
                        == (engine == .omlx || engine == .mlxServe), "Advertisement was confused with model residency")
            let loaded = RuntimeObservation(health: .ready, models: ["org/fixture"], loaded: ["org/fixture"])
            try require(ExternalBenchmarks.accepts(loaded, profile: profile, model: "org/fixture"), "Exact loaded/advertised ID was rejected")
            try require(!ExternalBenchmarks.accepts(loaded, profile: profile, model: "org/fixture-extra"), "A model substring was accepted")
            for endpoint in ["http://localhost:12345", "http://127.0.0.2:12345", "http://remote.invalid:12345",
                             "http://user:secret@127.0.0.1:12345", "http://127.0.0.1:12345/v1",
                             "http://127.0.0.1:12345?secret=1"] {
                let other = RuntimeProfile(id: "fixture", engine: engine, endpoint: URL(string: endpoint)!)
                try require(!ExternalBenchmarks.accepts(loaded, profile: other, model: "org/fixture"), "Nonliteral or credentialed origin was accepted")
            }
            try require(!ExternalBenchmarks.accepts(RuntimeObservation(health: .starting, models: ["org/fixture"], loaded: ["org/fixture"]),
                                                   profile: profile, model: "org/fixture"), "A starting server was accepted")
        }
    }

    private static func strictScoringAndPrivacy(_ directory: URL) async throws -> ExternalBenchmarks.Record {
        let model = "/private/SECRET_MODEL_PATH/with spaces"
        let fixture = ExternalBenchmarkFixture(model: model,
            answers: [#"{"id":"AB-708","aantal":3,"totaal_cent":4182}"#, "```swift\n50\n```",
                      "[4,11,3,12,8,1,2,4]", "AP,DS", ""],
            finishes: ["stop", "stop", "length", "stop", "stop"])
        let history = BenchmarkHistory(directory: directory)
        let data = try await execute(history, fixture: fixture, model: model)
        let record = try JSONDecoder().decode(ExternalBenchmarks.Record.self, from: data)
        try require(record.samples.map(\.verdict) == [.passed, .invalidFormat, .tokenLimit, .wrongAnswer, .missingFinalAnswer],
                    "Strict formatting, truncation, wrong answers or reasoning-only output scored incorrectly")
        try require(record.samples.map(\.workload) == BenchmarkSuite.Workload.allCases && record.samples.allSatisfy { $0.round == 1 },
                    "A workload was omitted or attributed to the wrong round")
        let raw = String(decoding: data, as: UTF8.self)
        let saved = try Data(contentsOf: directory.appendingPathComponent(ExternalBenchmarks.filename))
        for secret in [model, "SECRET_", "127.0.0.1", "Factuur", "AB-708", "```", "DS,AP"] {
            try require(!raw.contains(secret) && !String(decoding: saved, as: UTF8.self).contains(secret), "External evidence retained private request or response text")
        }
        let idle = ExternalBenchmarkFixture()
        let listed = try await ExternalBenchmarks.execute(["history"], history: history, transport: idle,
            resources: { throw ExternalBenchmarkCheckFailure(message: "History must not sample system resources") })
        try require(try JSONDecoder().decode([ExternalBenchmarks.Record].self, from: listed).count == 1,
                    "External evidence could not be read back")
        try require(await idle.counts().calls == 0, "History contacted an external service")
        try require(try history.read().isEmpty, "External chat evidence entered private-launcher history")
        return record
    }

    private static func missingLoadedModelsNeverGenerate(_ root: URL) async throws {
        for engine in [RuntimeID.basalt, .strata] {
            let fixture = ExternalBenchmarkFixture(engine: engine, loaded: "org/other")
            let history = BenchmarkHistory(directory: root.appendingPathComponent("unloaded-" + engine.rawValue))
            try await rejectsAsync { _ = try await execute(history, fixture: fixture, engine: engine) }
            try require(await fixture.counts().posts == 0, "A cached but unloaded model received inference")
            try require(!FileManager.default.fileExists(atPath: history.directory.appendingPathComponent(ExternalBenchmarks.filename).path), "Rejected residency was persisted as benchmark evidence")
        }
        let noTelemetryResidency = ExternalBenchmarkFixture(engine: .strata, loaded: nil)
        try await rejectsAsync { _ = try await execute(BenchmarkHistory(directory: root.appendingPathComponent("strata-unknown")), fixture: noTelemetryResidency, engine: .strata) }
        try require(await noTelemetryResidency.counts().posts == 0, "Unknown Strata residency caused inference")
    }

    private static func failuresNeverRetry(_ root: URL) async throws {
        for (name, fixture) in [("busy", ExternalBenchmarkFixture(status: 503)), ("redirect", ExternalBenchmarkFixture(redirect: true))] {
            let history = BenchmarkHistory(directory: root.appendingPathComponent(name))
            do {
                _ = try await execute(history, fixture: fixture)
                throw ExternalBenchmarkCheckFailure(message: "Rejected chat response was accepted")
            } catch let error as RuntimeError {
                try require(!error.message.contains("SECRET_") && !error.message.contains("org/fixture"), "A service failure exposed model or response text")
            }
            try require(await fixture.counts().posts == 1, "Failed external inference was retried")
            try require(!FileManager.default.fileExists(atPath: history.directory.appendingPathComponent(ExternalBenchmarks.filename).path), "A partial external run was saved")
        }
    }

    private static func corruptionIsPreserved(_ directory: URL, record: ExternalBenchmarks.Record) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent(ExternalBenchmarks.filename)
        let history = BenchmarkHistory(directory: directory)
        var invalid = try JSONSerialization.jsonObject(with: BenchmarkHistory.encode([record])) as! [[String: Any]]
        var samples = invalid[0]["samples"] as! [[String: Any]]
        samples[0]["generatedTokens"] = 513
        invalid[0]["samples"] = samples
        for data in [Data("broken".utf8), try JSONSerialization.data(withJSONObject: invalid)] {
            try data.write(to: file)
            let fixture = ExternalBenchmarkFixture()
            try await rejectsAsync { _ = try await execute(history, fixture: fixture) }
            try require(try Data(contentsOf: file) == data, "Corrupt external evidence was overwritten")
            try require(await fixture.counts().calls == 0, "Inference started before corrupt evidence was checked")
            try await rejectsAsync {
                _ = try await ExternalBenchmarks.execute(["history"], history: history, transport: fixture,
                    resources: { throw ExternalBenchmarkCheckFailure(message: "Unexpected resource sample") })
            }
        }
    }

    private static func boundedSeparateHistory(_ directory: URL, record: ExternalBenchmarks.Record) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let privateFile = directory.appendingPathComponent("benchmarks-v1.json")
        let untouched = Data("USER_PRIVATE_HISTORY".utf8)
        try untouched.write(to: privateFile)
        try BenchmarkHistory.encode(Array(repeating: record, count: 100))
            .write(to: directory.appendingPathComponent(ExternalBenchmarks.filename))
        let history = BenchmarkHistory(directory: directory)
        let fixture = ExternalBenchmarkFixture(engine: .mlxServe)
        _ = try await execute(history, fixture: fixture, engine: .mlxServe, rounds: 2)
        let saved = try JSONDecoder().decode([ExternalBenchmarks.Record].self,
            from: Data(contentsOf: directory.appendingPathComponent(ExternalBenchmarks.filename)))
        try require(saved.count == 100 && saved[0].engine == .mlxServe && saved[0].samples.count == 10,
                    "External history was not bounded or did not retain the complete newest run")
        try require(try Data(contentsOf: privateFile) == untouched, "External persistence modified private-launcher evidence")
    }

    private static func cancellationStopsInference(_ directory: URL) async throws {
        let fixture = ExternalBenchmarkFixture(stall: true)
        let history = BenchmarkHistory(directory: directory)
        let task = Task { try await execute(history, fixture: fixture) }
        await fixture.waitForPost()
        task.cancel()
        do {
            _ = try await task.value
            throw ExternalBenchmarkCheckFailure(message: "Cancelled external inference completed")
        } catch is CancellationError { }
        try require(await fixture.counts().posts == 1, "Cancellation retried inference")
        try require(!FileManager.default.fileExists(atPath: directory.appendingPathComponent(ExternalBenchmarks.filename).path), "Cancelled evidence was persisted")
    }

    private static func resourceGuards(_ root: URL) async throws {
        let preflight = ExternalBenchmarkResourceFixture()
        preflight.elevate()
        let idle = ExternalBenchmarkFixture()
        try await rejectsAsync {
            _ = try await ExternalBenchmarks.execute(["run", "omlx", "12345", "org/fixture"],
                history: BenchmarkHistory(directory: root.appendingPathComponent("pressure-before")),
                transport: idle, resources: preflight.sample)
        }
        try require(await idle.counts().calls == 0, "Elevated memory pressure allowed an external request")
        let resources = ExternalBenchmarkResourceFixture()
        let stalled = ExternalBenchmarkFixture(stall: true, pressure: resources)
        let directory = root.appendingPathComponent("pressure-during")
        do {
            _ = try await ExternalBenchmarks.execute(["run", "omlx", "12345", "org/fixture"],
                history: BenchmarkHistory(directory: directory), transport: stalled, resources: resources.sample)
            throw ExternalBenchmarkCheckFailure(message: "An in-flight external request ignored memory pressure")
        } catch let error as RuntimeError {
            try require(error.message.contains("Memory pressure"), "The resource guard did not stop in-flight inference")
        }
        try require(await stalled.counts().posts == 1, "Resource pressure retried inference")
        try require(!FileManager.default.fileExists(atPath: directory.appendingPathComponent(ExternalBenchmarks.filename).path), "Resource-aborted evidence was persisted")
    }

    private static func execute(_ history: BenchmarkHistory, fixture: ExternalBenchmarkFixture,
                                engine: RuntimeID = .omlx, model: String = "org/fixture", rounds: Int = 1) async throws -> Data {
        let resources = ExternalBenchmarkResourceFixture()
        return try await ExternalBenchmarks.execute(["run", engine.rawValue, "12345", model, "--rounds", String(rounds)],
            history: history, transport: fixture, resources: resources.sample)
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw ExternalBenchmarkCheckFailure(message: message) }
    }

    private static func rejects(_ work: () throws -> Void) throws {
        do { try work() }
        catch { return }
        throw ExternalBenchmarkCheckFailure(message: "Invalid external input or evidence was accepted")
    }

    private static func rejectsAsync(_ work: () async throws -> Void) async throws {
        do { try await work() }
        catch { return }
        throw ExternalBenchmarkCheckFailure(message: "Invalid external input or evidence was accepted")
    }
}

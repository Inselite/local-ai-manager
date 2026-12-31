import Foundation

typealias ServingOutput = @Sendable (_ status: Int, _ mime: String, _ body: Data) async throws -> Void

enum ServingError: Error {
    case invalid(String), invalidContext, upstream
}

/// Only measured, locally resolvable configurations can reach the launcher. Neither
/// a model path nor a server address is accepted from a chat client.
struct ServingSelection: Equatable, Sendable {
    enum Preset: String, CaseIterable { case performance, memorySaver = "memory-saver" }
    let request: BenchmarkRecommendation.Request
    let preset: Preset
    var agentID: String?
    var agentIdentity: AgentModel.Identity?
    var agentLabel: String?
    var agentPreset: String?
    var evidence: String?
    var thinking: BenchmarkSuite.Thinking = .off

    init(workload: String, options: [String: String]) throws {
        guard let preset = Preset(rawValue: options["--preset"] ?? "performance") else {
            throw RuntimeError("Choose --preset performance|memory-saver.")
        }
        var values = options
        values["--priority"] = preset == .performance ? "speed" : "memory"
        request = try .init(workload, options: values)
        self.preset = preset
    }

    func selecting(_ alias: String) throws -> Self {
        if alias == "local" || alias == preset.rawValue { return self }
        guard Preset(rawValue: alias) != nil else { throw ServingError.invalid("Unknown model alias. See /v1/models.") }
        return try replacing(["preset": alias])
    }

    func replacing(_ changes: [String: Any]) throws -> Self {
        let allowed: Set<String> = ["workload", "preset", "context", "engine", "model_sha256", "prefer"]
        guard changes.allSatisfy({ allowed.contains($0.key) && ($0.key == "context" || $0.value is String) }) else {
            throw ServingError.invalid("Unsupported session option or type.")
        }
        let workload = changes["workload"] as? String ?? request.workload.rawValue
        var values = ["--engine": changes["engine"] as? String ?? request.engine?.rawValue ?? "auto",
                      "--model-sha256": changes["model_sha256"] as? String ?? request.modelSHA256 ?? "auto",
                      "--prefer": changes["prefer"] as? String ?? request.preference.rawValue,
                      "--preset": changes["preset"] as? String ?? preset.rawValue]
        if let value = changes["context"] {
            guard let n = NativeStatus.bytes(value) else { throw ServingError.invalid("Expected a token count.") }
            values["--context"] = String(n)
        } else if workload == request.workload.rawValue { values["--context"] = String(request.context) }
        do { return try Self(workload: workload, options: values) }
        catch let error as RuntimeError { throw ServingError.invalid(error.message) }
    }
}

/// Exactly one foreground operation, including launch and teardown. Actor isolation
/// by itself would allow another request to switch the server across an await.
actor ServingSession {
    private struct Resident {
        let token = UUID()
        let name: String
        var memoryBytes: UInt64?
        let version: String?
        var tokensPerSecond: Double?
        let selection: ServingSelection
        let launch: BenchmarkCommand.Launch
        var server: BenchmarkServer { launch.server }
    }

    struct Model: Sendable {
        let name: String
        let digest: String
        let engine: RuntimeID
        let context: Int
        let memoryBytes: UInt64?
        let privatePort: Int
        let token: UUID
    }

    struct State: Sendable {
        let revision: UInt64
        let busy: Bool
        let model: Model?
        let error: String?
    }

    private let history: BenchmarkHistory
    private let idle: Duration
    private var preferred: ServingSelection
    private var resident: Resident?
    private var lease: FileHandle?
    private var operation: Task<Void, Error>?
    private var nextAgentTurn: CheckedContinuation<Void, Never>?
    private var retiring = false
    private var lastUse = ContinuousClock.now
    private let changed: (@Sendable (State) -> Void)?
    private var revision: UInt64 = 0
    private var sessionError: String?
    private var closed = false
    // Only the native sheet can supply this plan. A client cannot select a path,
    // alter the plan, or bring it back after unload.
    private let manualPlan: BenchmarkCommand.Plan?
    // Only the dedicated coding-agent listener has a catalog, never the measured API.
    private var agents: [AgentModel]?
    private var refreshing: Task<[AgentModel], Error>?
    private var syncFailed = false

    init(selection: ServingSelection, idle: Duration, history: BenchmarkHistory,
         manualPlan: BenchmarkCommand.Plan? = nil, agents: [AgentModel]? = nil,
         changed: (@Sendable (State) -> Void)? = nil) {
        self.agents = agents
        self.preferred = selection
        self.manualPlan = manualPlan
        self.idle = idle
        self.history = history
        self.changed = changed
    }

    static func run(workload: String, options: [String: String], history: BenchmarkHistory, agents: [AgentModel]? = nil) async throws {
        guard let port = Int(options["--port"] ?? "11480"), (1024...65535).contains(port),
              let seconds = Int(options["--idle-seconds"] ?? "300"), (1...86400).contains(seconds) else {
            throw RuntimeError("Choose a loopback port 1024–65535 and an idle timeout of 1–86400 seconds.")
        }
        let selection = try ServingSelection(workload: workload, options: options)
        let session = Self(selection: selection, idle: .seconds(seconds), history: history, agents: agents)
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    try await ServingHTTP.run(port: port) { method, path, body, output in
                        try await session.handle(method, path, body, output: output)
                    }
                }
                if let agents, CodingAgentLauncher.automatic {
                    group.addTask {
                        await session.syncCatalog(initial: agents)
                        while true {
                            try await Task.sleep(for: .seconds(180))
                            await session.syncCatalog()
                        }
                    }
                }
                group.addTask {
                    while true {
                        try await Task.sleep(for: .seconds(1))
                        await session.maintain()
                    }
                }
                defer { group.cancelAll() }
                _ = try await group.next()
            }
        } catch {
            await session.shutdown()
            if error is CancellationError || Task.isCancelled { return }
            throw error
        }
        await session.shutdown()
    }

    // Refresh immutable pins, not the resident or its lease. A running generation
    // keeps its original server; the next request resolves the new inventory.
    private func refreshCatalog(initial: [AgentModel]? = nil) async throws -> [AgentModel] {
        if let refreshing { return try await refreshing.value }
        let task = Task {
            let catalog: [AgentModel]
            if let initial { catalog = initial } else { catalog = try await AgentModel.discover() }
            try await CodingAgentLauncher.configure(catalog: catalog)
            agents = catalog
            return catalog
        }
        refreshing = task
        defer { refreshing = nil }
        do {
            let catalog = try await task.value
            syncFailed = false
            return catalog
        } catch {
            syncFailed = true
            throw error
        }
    }

    private func syncCatalog(initial: [AgentModel]? = nil) async {
        do { _ = try await refreshCatalog(initial: initial) }
        catch { NSLog("Local model sync failed: %@", error.localizedDescription) }
    }

    func maintain() async {
        guard operation == nil, !retiring, !closed, let resident else { return }
        if lastUse.duration(to: .now) >= idle {
            await unload()
            return
        }
        guard resident.server.child.running else {
            sessionError = "The private model server exited. Load the model again to recover."
            await unload()
            return
        }
        do { try BenchmarkResources.sample().check(baseline: resident.launch.before.swapBytes) }
        catch {
            sessionError = error.localizedDescription
            await unload()
            return
        }
        // Only this session's live child grants permission to sample its private endpoint.
        let reported = await RuntimeClient().observe(resident.server.profile)
        guard operation == nil, !retiring, !closed, self.resident?.token == resident.token else { return }
        guard resident.server.child.running else {
            sessionError = "The private model server exited. Load the model again to recover."
            await unload()
            return
        }
        let nativeResidency = resident.server.profile.engine == .ollama || resident.server.profile.engine == .splash
        guard reported.health == .ready, !nativeResidency || reported.loaded.contains(resident.server.modelID) else {
            sessionError = "The private model lost readiness or residency. Load the model again to recover."
            await unload()
            return
        }
        self.resident?.memoryBytes = reported.health == .ready ? reported.memoryBytes : nil
        publish()
    }

    func snapshot() -> State {
        let model: Model?
        if let resident, resident.server.child.running {
            model = Model(name: resident.name, digest: resident.launch.conditions.modelSHA256,
                          engine: resident.server.profile.engine, context: resident.launch.conditions.context,
                          memoryBytes: resident.memoryBytes, privatePort: resident.server.profile.port,
                          token: resident.token)
        } else { model = nil }
        return State(revision: revision, busy: operation != nil || retiring, model: model, error: sessionError)
    }

    private func publish() {
        revision &+= 1
        changed?(snapshot())
    }

    func load(_ selection: ServingSelection) async throws {
        try await execute { try await self.warm(selection) }
    }

    private func warm(_ selection: ServingSelection) async throws {
        if let manualPlan {
            guard resident == nil else { throw RuntimeError("Stop the configured session before changing models.") }
            lease = try history.claim()
            defer { if resident == nil { releaseLease() } }
            _ = try await start(manualPlan, selection: selection, expected: nil)
        } else { _ = try await activate(selection) }
        preferred = selection
    }

    func unload(token: UUID) async throws {
        try await execute { try await self.release(token: token) }
    }

    private func release(token: UUID) async throws {
        guard resident?.token == token else { throw RuntimeError("The loaded model changed. Refresh before unloading.") }
        await unload()
    }

    func cancelRequest() { operation?.cancel() }

    func shutdown() async {
        closed = true
        retiring = true
        publish()
        let pending = operation
        pending?.cancel()
        _ = try? await pending?.value
        await unload()
    }

    private func execute(_ work: @escaping @Sendable () async throws -> Void) async throws {
        guard !closed, operation == nil, !retiring else {
            throw RuntimeError("A session operation is already in progress or the session is stopping.")
        }
        sessionError = nil
        let task = Task { try await work() }
        operation = task
        publish()
        defer {
            operation = nil
            lastUse = .now
            publish()
            nextAgentTurn?.resume()
            nextAgentTurn = nil
        }
        do {
            try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        } catch ServingError.invalid(let message) {
            // The caller gets a 400. A rejected override is not a server failure.
            throw ServingError.invalid(message)
        } catch {
            if case ServingError.upstream = error { sessionError = "The private server returned an invalid response." }
            else if !(error is CancellationError), !closed { sessionError = error.localizedDescription }
            throw error
        }
    }

    private func unload(keepLease: Bool = false) async {
        retiring = true
        let old = resident
        resident = nil
        publish()
        await old?.launch.stop()
        if !keepLease { releaseLease() }
        retiring = false
        publish()
    }

    private func releaseLease() {
        try? lease?.close()
        lease = nil
    }

    private func activate(_ selection: ServingSelection) async throws -> Resident {
        try Task.checkCancellation()
        if let current = resident, current.server.child.running && current.selection == selection {
            do { try BenchmarkResources.sample().check(baseline: current.launch.before.swapBytes) }
            catch { await unload(); throw error }
            return current
        }
        guard manualPlan == nil else { throw ServingError.invalid("Load this model again from Enhancements.") }
        if lease == nil { lease = try history.claim() }
        defer { if resident == nil { releaseLease() } }
        if let agents {
            guard let model = agents.first(where: { $0.id == selection.agentID }) else {
                throw ServingError.invalid("Unknown local model. See /v1/models.")
            }
            // Validate the exact selection before taking down the current process.
            let plan = try model.plan(thinking: selection.thinking)
            try Task.checkCancellation()
            if resident != nil { await unload(keepLease: true) }
            return try await start(plan, selection: selection, expected: model.expected)
        }
        let request = selection.request, track = request.workload.track
        let records = try history.read().filter { request.workload.includes($0.conditions.suite) }
        let inventory = try await BenchmarkInventory.discover(records)
        try Task.checkCancellation()
        func rank() throws -> BenchmarkRecommendation.Report {
            try BenchmarkRecommendation.rank(request, records: records, inventory: inventory, system: BenchmarkResources.sample(),
                                             machine: BenchmarkCommand.machine(), os: ProcessInfo.processInfo.operatingSystemVersionString)
        }
        var report = try rank()
        if resident != nil {
            // A running model can consume the very capacity needed by its successor.
            // Don't disrupt it for missing files, failed evidence, or an incompatible pin.
            guard report.recommendation != nil || report.excluded.contains(where: {
                $0.shortfallBytes != nil && $0.exclusions.count == 1
            }) else { throw RuntimeError(report.explanation) }
            try Task.checkCancellation()
            await unload(keepLease: true)
            report = try rank()
        }
        guard let winner = report.recommendation else { throw RuntimeError(report.explanation) }
        try Task.checkCancellation()
        let plan = try BenchmarkCommand.Plan(measured: winner, inventory: inventory, track: track)
        return try await start(plan, selection: selection, expected: winner)
    }

    private func start(_ plan: BenchmarkCommand.Plan, selection: ServingSelection,
                       expected: BenchmarkRecommendation.Option?) async throws -> Resident {
        let launch = try await BenchmarkCommand.launch(plan, expected: expected)
        do {
            let version = try await BenchmarkCommand.guarded(baseline: launch.before.swapBytes) {
                try await launch.server.waitUntilReady()
            }
            try Task.checkCancellation()
            guard launch.server.child.running, expected == nil || version == expected?.configuration.serverVersion else {
                throw RuntimeError("The private server no longer matches the measured version.")
            }
            let reported = try await BenchmarkCommand.guarded(baseline: launch.before.swapBytes) {
                try await Self.loadAndObserve(launch.server, context: launch.conditions.context)
            }
            try Task.checkCancellation()
            guard launch.server.child.running else { throw RuntimeError("The private model server exited during loading.") }
            let ready = Resident(name: plan.model.label,
                                 memoryBytes: reported.health == .ready ? reported.memoryBytes : nil,
                                 version: version, selection: selection, launch: launch)
            resident = ready
            publish()
            return ready
        } catch {
            await launch.stop()
            throw error
        }
    }

    /// Ollama binds before loading weights. An empty native request only preloads
    /// the already-snapshotted model; no prompt, download, or external endpoint is used.
    private static func loadAndObserve(_ server: BenchmarkServer, context: Int) async throws -> RuntimeObservation {
        try Task.checkCancellation()
        guard server.child.running else { throw RuntimeError("The private model server exited during loading.") }
        if server.profile.engine == .ollama {
            var request = URLRequest(url: server.profile.endpoint.appendingPathComponent("api/generate"))
            request.httpMethod = "POST"
            request.timeoutInterval = 120
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: [
                "model": server.modelID, "stream": false, "keep_alive": -1,
                "options": ["num_ctx": context]
            ])
            let reply = try await RuntimeURLSessionTransport().send(request, maximumResponseBytes: 16 * 1024)
            struct Completion: Decodable { let done: Bool }
            guard reply.response.statusCode == 200,
                  (try? JSONDecoder().decode(Completion.self, from: reply.data))?.done == true else {
                throw RuntimeError("The private Ollama server could not preload the measured model.")
            }
        }
        let reported = await RuntimeClient().observe(server.profile)
        try Task.checkCancellation()
        let nativeResidency = server.profile.engine == .ollama || server.profile.engine == .splash
        guard server.child.running, reported.health == .ready,
              !nativeResidency || reported.loaded.contains(server.modelID) else {
            throw RuntimeError("The private server did not confirm the measured model is loaded.")
        }
        return reported
    }

    private func status() throws -> Data {
        var result: [String: Any] = ["busy": operation != nil || retiring, "loaded": false,
                                     "workload": preferred.request.workload.rawValue, "preset": preferred.preset.rawValue]
        if manualPlan != nil { result["preset"] = "manual"; result["workload"] = "manual" }
        if agents != nil { result["preset"] = "agents"; result["syncFailed"] = syncFailed }
        if let current = resident, current.server.child.running {
            let c = current.launch.conditions
            result["loaded"] = true
            result["activePreset"] = manualPlan == nil ? current.selection.preset.rawValue : "manual"
            if let id = current.selection.agentID {
                result["activePreset"] = "agents"
                result["model"] = id
                result["modelName"] = current.selection.agentLabel
                result["optimization"] = current.selection.agentPreset
                result["evidence"] = current.selection.evidence
                result["engineVersion"] = current.version
                result["residentBytes"] = current.server.child.residentBytes
                result["memoryBytes"] = current.memoryBytes
                result["tokensPerSecond"] = current.tokensPerSecond
                result["quantization"] = current.launch.metadata.quantization
                result["kvFormat"] = c.settings?.enhancement?.kv.rawValue ?? "auto"
                result["speculation"] = c.draftSHA256 == nil ? (c.settings?.enhancement?.speculation.rawValue ?? "off") : "dflash2"
            }
            result["engine"] = current.server.profile.engine.rawValue
            result["modelSHA256"] = c.modelSHA256
            result["context"] = c.context
            result["memoryMode"] = (c.memoryMode ?? .standard).rawValue
            result["expertCacheMiB"] = c.expertCacheMiB
            result["maxTokens"] = c.settings?.maxTokens
            result["thinking"] = current.selection.thinking == .off ? c.settings?.thinking.rawValue : current.selection.thinking.rawValue
            result["loops"] = c.loopOverride ?? current.launch.metadata.loops
            if let policy = c.settings?.enhancement {
                result["qwenLoop"] = policy.loop.rawValue
                result["speculation"] = policy.speculation.rawValue
                result["kvFormat"] = policy.kv.rawValue
                result["adapterSHA256"] = policy.adapterSHA256
            }
        }
        return try JSONSerialization.data(withJSONObject: result, options: .sortedKeys)
    }

    private func recordSpeed(_ speed: Double, token: UUID) {
        guard speed.isFinite, speed > 0, resident?.token == token else { return }
        resident?.tokensPerSecond = speed
    }

    private func perform(_ path: String, _ body: Data, output: @escaping ServingOutput) async throws {
        try Task.checkCancellation()
        if path == "/v1/chat/completions" {
            let chat = try ServingChat(body, agent: agents != nil)
            if manualPlan != nil && chat.model != "local" { throw ServingError.invalid("Use model local for a configured session.") }
            var selection = preferred
            if let agents {
                guard let model = agents.first(where: { $0.id == chat.model }) else {
                    throw ServingError.invalid("Unknown local model. See /v1/models.")
                }
                selection.agentID = model.id
                selection.agentIdentity = model.launchIdentity
                selection.agentLabel = model.label
                selection.agentPreset = model.presetName
                if model.reasoning {
                    selection.thinking = chat.requestedThinking ? chat.thinking : model.tuning.thinking
                    if model.requiresThinking, selection.thinking == .off { selection.thinking = .low }
                }
                selection.evidence = model.evidence(thinking: selection.thinking)
            } else {
                selection = try preferred.selecting(chat.model)
            }
            let current = try await activate(selection)
            let server = current.server
            guard var policy = current.launch.conditions.settings else { throw ServingError.upstream }
            // Some templates support a thinking switch but not an engine launch flag.
            if selection.thinking != .off { policy.thinking = selection.thinking }
            let settings = policy
            let token = current.token
            do {
                try await BenchmarkCommand.guarded(baseline: current.launch.before.swapBytes) {
                    guard server.child.running else { throw ServingError.upstream }
                    try await chat.send(profile: server.profile, modelID: server.modelID, settings: settings,
                                        progress: { speed in await self.recordSpeed(speed, token: token) }, output: output)
                }
            } catch ServingError.invalid(let message) { throw ServingError.invalid(message) }
            catch {
                // A lost connection doesn't prove generation stopped. Dispose of this
                // private process group rather than admitting a second prompt to it.
                await unload()
                throw error
            }
        } else {
            guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
                throw ServingError.invalid("Expected a JSON object.")
            }
            if path == "/v1/unload" {
                guard object.isEmpty else { throw ServingError.invalid("Unload takes an empty object.") }
                await unload()
            } else {
                guard agents == nil else { throw ServingError.invalid("Choose a local model in the chat request.") }
                guard manualPlan == nil else { throw ServingError.invalid("Change this configuration in Enhancements, not over HTTP.") }
                let selection = try preferred.replacing(object)
                _ = try await activate(selection)
                preferred = selection
            }
            try await output(200, "application/json", status())
        }
    }

    func handle(_ method: String, _ path: String, _ body: Data, output: @escaping ServingOutput) async throws {
        func fail(_ code: Int, _ message: String) async throws {
            let data = try JSONSerialization.data(withJSONObject: ["error": ["message": message]])
            try await output(code, "application/json", data)
        }
        guard !closed else { return try await fail(503, "This local API session has stopped.") }
        switch (method, path) {
        case ("GET", "/health"):
            try await output(200, "application/json", status())
        case ("GET", "/v1/models"), ("POST", "/v1/refresh"):
            if method == "POST" {
                guard agents != nil, CodingAgentLauncher.automatic else { return try await fail(404, "Automatic sync is not enabled.") }
                guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any], object.isEmpty else {
                    return try await fail(400, "Refresh takes an empty object.")
                }
                do { _ = try await refreshCatalog() }
                catch { return try await fail(503, "Unable to update the managed coding-agent providers.") }
            }
            let ids = agents?.map(\.id) ?? (manualPlan == nil ? ["local"] + ServingSelection.Preset.allCases.map(\.rawValue) : ["local"])
            let rows = ids.map { ["id": $0, "object": "model", "owned_by": "local"] }
            let data = try JSONSerialization.data(withJSONObject: ["object": "list", "data": rows] as [String: Any])
            try await output(200, "application/json", data)
        case ("POST", "/v1/cancel"):
            guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any], object.isEmpty else {
                return try await fail(400, "Cancel takes an empty object.")
            }
            cancelRequest()
            try await output(202, "application/json", status())
        case ("POST", "/v1/session"), ("POST", "/v1/unload"), ("POST", "/v1/chat/completions"):
            // An agent can start a tool-result turn as soon as it sees the
            // terminal delta, while the previous stream is still closing.
            if agents != nil, path == "/v1/chat/completions", operation != nil, nextAgentTurn == nil {
                await withCheckedContinuation { nextAgentTurn = $0 }
                try Task.checkCancellation()
            }
            guard operation == nil, !retiring else { return try await fail(409, "A session operation is already in progress.") }
            do {
                try await execute { try await self.perform(path, body, output: output) }
            } catch ServingError.invalid(let message) { try await fail(400, message) }
            catch is CancellationError { try await fail(409, "Operation cancelled.") }
            catch ServingError.upstream { try await fail(502, "The private server did not return a valid response.") }
            catch let failure as RuntimeError where agents != nil {
                if let bytes = failure.shortfallBytes {
                    let gap = String(format: "%.2f", Double(bytes) / 1_073_741_824)
                    try await fail(400, "Not enough memory after reserve. Free \(gap) GiB or choose a smaller local model.")
                } else {
                    try await fail(503, "Local model unavailable. Check the installed runtime, memory pressure and benchmark lock.")
                }
            }
            catch { try await fail(503, "Session unavailable. Check recommendations, memory and the benchmark lock.") }
        default: try await fail(404, "Unknown local API route.")
        }
    }
}

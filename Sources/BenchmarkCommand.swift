import Foundation
import Darwin

/// The CLI is a client of the same cancellable operation as a future native control.
enum BenchmarkCommand {
    private static let usage = "Usage: --benchmark list | \(LlamaBuild.usage) | adapter install|verify|remove 2|3 | inspect MODEL [--context N] [--draft DIRECTORY] [--expert-cache-mib N] [--loops 1-4] | history | compare | recommend WORKLOAD [--context N] [--priority speed|memory] [--prefer uncensored|neutral] [--engine ID] [--model-sha256 SHA] | serve WORKLOAD [--preset performance|memory-saver] [--engine ID] [--model-sha256 SHA] [--context N] [--prefer uncensored|neutral] [--port N] [--idle-seconds N] | external history | external run ENGINE PORT MODEL [--rounds N] | run ENGINE MODEL [--suite quick|quality|intelligence|retrieval] [--rounds 1-10] [--context 2048-67584] [--max-tokens 96-2048] [--thinking off|low|high|xhigh] [--prefix shared|isolated] [--memory standard|mapped|streamed|resident] [--expert-cache-mib 1024-16384] [--loops 1-4] [--executable PATH] [--draft DIRECTORY] [--qwen-loop off|2|3|adaptive] [--speculation off|mtp|dflash2] [--kv-format auto|int8|bf16|nvfp4|int4]"

    private static func options(_ args: [String], allowed: Set<String>) throws -> [String: String] {
        guard args.count.isMultiple(of: 2) else { throw RuntimeError(usage) }
        var values: [String: String] = [:]
        for i in stride(from: 2, to: args.count, by: 2) {
            let key = args[i]
            guard allowed.contains(key), values[key] == nil else { throw RuntimeError(usage) }
            values[key] = args[i + 1]
        }
        return values
    }

    private static func contextSize(_ value: String?) throws -> Int {
        guard let n = Int(value ?? "2048"), BenchmarkMemoryPlan.contexts.contains(n) else { throw RuntimeError(usage) }
        return n
    }

    private static func loopCount(_ value: String?) throws -> Int? {
        guard let value else { return nil }
        guard let loops = Int(value), (1...4).contains(loops) else { throw RuntimeError(usage) }
        return loops
    }

    private static func expertSize(_ value: String?) throws -> Int {
        guard let value else { return BenchmarkMemoryPlan.defaultExpertMiB }
        guard let size = Int(value), BenchmarkMemoryPlan.expertRange.contains(size) else { throw RuntimeError(usage) }
        return size
    }

    // Count the same visible shards included in the isolated draft. Check again
    // after cloning, so a changed or incomplete cache cannot pass admission.
    static func draftSize(_ directory: URL) throws -> UInt64 {
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        var size: UInt64 = 0
        for file in files where file.pathExtension == "safetensors" {
            try Task.checkCancellation()
            let values = try file.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true, let bytes = values.fileSize, bytes > 0, UInt64(bytes) <= (16 << 30) - size else {
                throw RuntimeError("Missing or oversized draft weights.")
            }
            size += UInt64(bytes)
        }
        let config = directory.appendingPathComponent("config.json").resolvingSymlinksInPath()
        guard size > 0, (try? config.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            throw RuntimeError("A draft needs config.json and local safetensors weights.")
        }
        return size
    }

    struct Plan {
        let engine: RuntimeID
        let model: BenchmarkModel
        let rounds: Int
        let context: Int
        let executable: String?
        let draft: BenchmarkModel?
        let memoryMode: BenchmarkMemoryMode
        let expertMiB: Int
        let settings: BenchmarkSuite.Settings
        let track: BenchmarkTrack
        let loops: Int?

        init(measured option: BenchmarkRecommendation.Option, inventory: BenchmarkInventory, track: BenchmarkTrack) throws {
            let c = option.configuration
            guard option.exclusions.isEmpty, let settings = c.settings,
                  let asset = inventory.models[c.modelSHA256]?.first(where: {
                      $0.label == option.model && $0.directory == [.mlx, .rapidMLX].contains(c.engine) && $0.metadata.variant == c.variant
                  }) else { throw RuntimeError("The recommended configuration is no longer available.") }
            engine = c.engine
            model = asset.selection
            rounds = 1
            context = c.context
            executable = nil
            draft = c.draftSHA256.flatMap { inventory.drafts[$0]?.selection }
            guard (engine == .splash) == (draft != nil) else { throw RuntimeError("The measured draft is unavailable.") }
            memoryMode = c.memoryMode
            expertMiB = c.expertCacheMiB ?? BenchmarkMemoryPlan.defaultExpertMiB
            self.settings = settings
            self.track = track
            loops = c.loopOverride
        }

        init(_ args: [String], agent: Bool = false) throws {
            guard args.count >= 2, let engine = RuntimeID(rawValue: args[0]),
                  [.ollama, .llamaCPP, .mlx, .splash, .rapidMLX].contains(engine) else { throw RuntimeError(usage) }
            self.engine = engine
            let values = try options(args, allowed: ["--rounds", "--context", "--executable", "--draft", "--memory",
                                                     "--expert-cache-mib", "--thinking", "--prefix", "--max-tokens", "--suite", "--loops",
                                                     "--qwen-loop", "--speculation", "--kv-format"])
            guard let track = BenchmarkTrack(rawValue: values["--suite"] ?? "quick"),
                  let count = Int(values["--rounds"] ?? (track == .quick ? "5" : "1")), (1...10).contains(count),
                  let maxTokens = Int(values["--max-tokens"] ?? (track == .intelligence ? "1024" : "512")),
                  let thinking = BenchmarkSuite.Thinking(rawValue: values["--thinking"] ?? "off"),
                  let prefix = BenchmarkSuite.Prefix(rawValue: values["--prefix"] ?? "shared"),
                  let mode = BenchmarkMemoryMode(rawValue: values["--memory"] ?? "standard"), mode.supports(engine),
                  mode == .streamed || values["--expert-cache-mib"] == nil else {
                throw RuntimeError(usage)
            }
            self.track = track
            loops = try loopCount(values["--loops"])
            guard loops == nil || engine == .llamaCPP else { throw RuntimeError("Loop selection requires a Dory2-capable llama-server.") }
            guard track == .quick || ([.splash, .llamaCPP].contains(engine) && prefix == .shared) else {
                throw RuntimeError("Quality, Intelligence and Retrieval require Splash or llama.cpp and manage their own cache isolation.")
            }
            memoryMode = mode
            expertMiB = try expertSize(values["--expert-cache-mib"])
            rounds = count
            let defaultContext = track == .retrieval ? 67_584 : (track == .quick ? 2_048 : 4_096)
            context = try contextSize(values["--context"] ?? String(defaultContext))
            guard (96...2048).contains(maxTokens), context >= maxTokens + 1536 else { throw RuntimeError(usage) }
            if track == .retrieval && context < 65_536 + maxTokens {
                throw RuntimeError("Retrieval needs the full 65536-token prompt plus the requested output budget.")
            }
            if !agent && track != .retrieval && context > 16_384 {
                throw RuntimeError("Contexts over 16384 are reserved for the retrieval suite.")
            }
            executable = values["--executable"].map(AppPaths.expand)
            guard (engine == .splash) == (values["--draft"] != nil), engine != .splash || executable == nil else {
                throw RuntimeError("Only packaged Splash accepts and requires --draft with a local DFlash2 directory, without --executable.")
            }
            draft = try values["--draft"].map { try BenchmarkModel.select($0) }
            guard draft?.directory != false else { throw RuntimeError("A draft must be a directory.") }
            model = try BenchmarkModel.select(args[1])
            settings = .init(maxTokens: maxTokens, thinking: thinking, prefix: prefix,
                             enhancement: try ModelEnhancement.parse(values, engine: engine, model: model))
            guard model.directory == [.mlx, .rapidMLX].contains(engine) else {
                throw RuntimeError("MLX and Rapid-MLX require a snapshot directory. GGUF engines require a single file or cached Ollama tag.")
            }
        }
    }

    static func main(_ arguments: [String]) -> Never {
        let signals = [SIGINT, SIGTERM, SIGHUP].map { number -> DispatchSourceSignal in
            signal(number, SIG_IGN)
            return DispatchSource.makeSignalSource(signal: number, queue: .global())
        }
        let job = Task.detached {
            do {
                let data = try await execute(arguments)
                FileHandle.standardOutput.write(data + Data([10]))
                exit(0)
            } catch {
                let cancelled = error is CancellationError || Task.isCancelled
                let message = cancelled ? "Benchmark cancelled." : error.localizedDescription
                FileHandle.standardError.write(Data((message + "\n").utf8))
                exit(cancelled ? 130 : 1)
            }
        }
        for source in signals { source.setEventHandler { job.cancel() }; source.resume() }
        withExtendedLifetime(signals) { dispatchMain() }
    }

    struct Inspection: Encodable {
        let metadata: BenchmarkMetadata
        let context: Int
        let memoryByEngine: [String: BenchmarkMemory]
        let system: BenchmarkResources
        let reserveBytes: UInt64
        let budgetBytes: UInt64
        let recommendations: [String: BenchmarkMemoryPlan.Advice]
    }

    struct Report: Encodable {
        let record: BenchmarkRecord
        let summary: BenchmarkRecord.Summary
    }

    static func execute(_ args: [String]) async throws -> Data {
        let history = BenchmarkHistory(directory: URL(fileURLWithPath: AppPaths.stateDir))
        switch args.first {
        case "list" where args.count == 1: return try BenchmarkHistory.encode(BenchmarkModel.candidates())
        case "agents":
            switch Array(args.dropFirst()) {
            case ["list"]: return try await BenchmarkHistory.encode(AgentModel.discover())
            case ["serve"]:
                let catalog = try await AgentModel.discover()
                try await ServingSession.run(workload: "coding", options: ["--port": "11481"], history: history, agents: catalog)
                return Data()
            default: throw RuntimeError("Usage: --benchmark agents list|serve")
            }
        case "runtime": return try await LlamaBuild.command(Array(args.dropFirst()), history: history)
        case "adapter" where args.count == 3:
            guard let n = Int(args[2]), [2, 3].contains(n) else { throw RuntimeError(usage) }
            let store = LoopAdapterStore()
            switch args[1] {
            case "install": try await history.exclusive { try await store.install(n) }
            case "verify": _ = try store.verify(n)
            case "remove": try await history.exclusive { try store.remove(n) }
            default: throw RuntimeError(usage)
            }
            return try BenchmarkHistory.encode(["passes": String(n), "state": args[1] == "remove" ? "removed" : "verified",
                                                "sha256": try LoopAdapterStore.digest(n)])
        case "external": return try await ExternalBenchmarks.execute(Array(args.dropFirst()), history: history)
        case "serve" where args.count >= 2:
            let values = try options(args, allowed: ["--context", "--preset", "--prefer", "--engine", "--model-sha256", "--port", "--idle-seconds"])
            try await ServingSession.run(workload: args[1], options: values, history: history)
            return Data()
        case "history" where args.count == 1: return try BenchmarkHistory.encode(history.read())
        case "compare" where args.count == 1: return try BenchmarkHistory.encode(history.comparisons())
        case "recommend" where args.count >= 2:
            let values = try options(args, allowed: ["--context", "--priority", "--prefer", "--engine", "--model-sha256"])
            let request = try BenchmarkRecommendation.Request(args[1], options: values)
            let report = try await BenchmarkRecommendation.current(request, records: history.read())
            return try BenchmarkHistory.encode(report)
        case "inspect" where args.count >= 2:
            let values = try options(args, allowed: ["--context", "--draft", "--expert-cache-mib", "--loops"])
            let expertMiB = try expertSize(values["--expert-cache-mib"])
            let model = try BenchmarkModel.select(args[1])
            guard !model.directory || values["--expert-cache-mib"] == nil else { throw RuntimeError(usage) }
            let metadata = try BenchmarkInspector.inspect(url: model.source, displayName: model.label)
                .selectingLoops(try loopCount(values["--loops"]))
            let context = try contextSize(values["--context"])
            let window = values["--context"] == nil ? min(context, metadata.contextLimit ?? context) : context
            let draft = try values["--draft"].map { path -> UInt64 in
                let selection = try BenchmarkModel.select(path)
                guard !model.directory, selection.directory else { throw RuntimeError("Only Splash accepts a local draft directory.") }
                return try draftSize(selection.source)
            }
            let system = try BenchmarkResources.sample()
            let engines: [RuntimeID] = values["--loops"] != nil ? [.llamaCPP] : (model.directory ? [.mlx] : [.ollama, .llamaCPP, .splash])
            var estimates: [String: BenchmarkMemory] = [:]
            var advice: [String: BenchmarkMemoryPlan.Advice] = [:]
            for engine in engines {
                let fit = try BenchmarkMemoryPlan(metadata, engine: engine, context: window, system: system,
                                                  draftBytes: draft, expertMiB: expertMiB)
                estimates[engine.rawValue] = fit.standard
                advice[engine.rawValue] = fit.advice
            }
            return try BenchmarkHistory.encode(Inspection(metadata: metadata, context: window, memoryByEngine: estimates,
                system: system, reserveBytes: system.reserveBytes, budgetBytes: system.budgetBytes, recommendations: advice))
        case "run":
            let plan = try Plan(Array(args.dropFirst()))
            let record = try await history.record { try await run(plan) }
            return try BenchmarkHistory.encode(Report(record: record, summary: record.summary))
        default: throw RuntimeError(usage)
        }
    }

    struct Launch {
        let home: URL
        let server: BenchmarkServer
        let metadata: BenchmarkMetadata
        let before: BenchmarkResources
        let memory: BenchmarkMemory
        let conditions: BenchmarkRecord.Conditions
        let executableSHA: String?
        let start: UInt64

        func stop() async {
            await server.child.stop()
            try? FileManager.default.removeItem(at: home)
        }
    }

    /// Both the benchmark and the local API use the same private snapshot and admission gates.
    static func launch(_ plan: Plan, expected: BenchmarkRecommendation.Option? = nil) async throws -> Launch {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("local-ai-benchmark-" + UUID().uuidString)
        try fm.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do { return try await prepare(plan, home: home, expected: expected) }
        catch {
            try? fm.removeItem(at: home)
            throw error
        }
    }

    private static func prepare(_ plan: Plan, home: URL, expected: BenchmarkRecommendation.Option?) async throws -> Launch {
        let target = home.appendingPathComponent(plan.model.directory ? "model" : "target.gguf")
        let draft = plan.draft.map { _ in home.appendingPathComponent("draft") }
        let initial = try BenchmarkInspector.inspect(url: plan.model.source, displayName: plan.model.label)
        let effective = try initial.selectingLoops(plan.loops)
        try plan.settings.validate(engine: plan.engine, family: initial.family, context: plan.context, track: plan.track)
        let tuning = plan.settings.enhancement
        try tuning?.validate(engine: plan.engine, metadata: effective, model: plan.model.source, draft: plan.draft?.source)
        let draftBytes = try plan.draft.map { try draftSize($0.source) }
        let preflight = try BenchmarkResources.sample()
        try preflight.check(estimate: expected?.requiredBytes)
        _ = try BenchmarkMemoryPlan(effective, engine: plan.engine, context: plan.context, system: preflight,
                                    draftBytes: draftBytes, expertMiB: plan.expertMiB, enhancement: tuning).admit(plan.memoryMode)
        func checkPreparation() throws {
            try BenchmarkResources.sample().check(baseline: preflight.swapBytes)
        }
        let launcher = try await BenchmarkServer.resolve(plan.engine, family: effective.family, executable: plan.executable,
                                                         installations: BenchmarkServer.installations())
        let executableSHA = try launcher.fingerprint(plan.engine)
        if let measured = expected?.configuration.executableSHA256, measured != executableSHA {
            throw RuntimeError("The measured engine changed before launch.")
        }
        if let passes = tuning?.loop.passes, !LoopAdapterStore().installed(passes) {
            throw RuntimeError("Download and verify the \(passes)× loop adapter in Enhancements first.")
        }
        var draftSHA: String?
        if let draft, let selection = plan.draft {
            draftSHA = try selection.snapshot(at: draft, checkResources: checkPreparation)
            guard try draftSize(draft) == draftBytes else { throw RuntimeError("Draft changed during preparation. Retry the benchmark.") }
        }
        let digest = try plan.model.snapshot(at: target, checkResources: checkPreparation)
        let cloned = try BenchmarkInspector.inspect(url: target, displayName: plan.model.label)
        guard cloned == initial else { throw RuntimeError("Model changed during preparation. Retry the benchmark.") }
        if let expected {
            let c = expected.configuration
            guard digest == c.modelSHA256, draftSHA == c.draftSHA256, effective.variant == c.variant,
                  effective.family == expected.family, effective.architecture == expected.architecture,
                  effective.quantization == expected.quantization else {
                throw RuntimeError("The local checkpoint or draft no longer matches the measured configuration.")
            }
        }
        let extraArguments = try tuning?.launchArguments(engine: plan.engine, metadata: effective, model: target, draft: draft,
                                                         home: home, thinking: plan.settings.thinking, launcher: launcher) ?? []
        let metadata = effective
        let before = try BenchmarkResources.sample()
        try before.check(estimate: expected?.requiredBytes, baseline: preflight.swapBytes)
        let admission = try BenchmarkMemoryPlan(metadata, engine: plan.engine, context: plan.context, system: before,
                                                draftBytes: draftBytes, expertMiB: plan.expertMiB, enhancement: tuning).admit(plan.memoryMode)
        let conditions = BenchmarkRecord.Conditions(suite: plan.track.version, modelSHA256: digest, draftSHA256: draftSHA,
            variant: metadata.variant, context: plan.context, rounds: plan.rounds, machine: machine(), physicalBytes: before.physicalBytes,
            os: ProcessInfo.processInfo.operatingSystemVersionString, memoryMode: plan.memoryMode == .standard ? nil : plan.memoryMode,
            expertCacheMiB: plan.memoryMode == .streamed ? plan.expertMiB : nil, settings: plan.settings, loopOverride: plan.loops)
        let start = DispatchTime.now().uptimeNanoseconds
        let server = try await BenchmarkServer.launch(engine: plan.engine, launcher: launcher, home: home, model: target,
                                                       digest: digest, metadata: metadata, context: plan.context, draft: draft,
                                                       admission: admission, loopOverride: plan.loops, extraArguments: extraArguments)
        return Launch(home: home, server: server, metadata: metadata, before: before, memory: admission.memory,
                      conditions: conditions, executableSHA: executableSHA, start: start)
    }

    static func run(_ plan: Plan) async throws -> BenchmarkRecord {
        let launch = try await launch(plan)
        let server = launch.server, before = launch.before, metadata = launch.metadata
        do {
            let result = try await guarded(baseline: before.swapBytes) {
                let version = try await server.waitUntilReady()
                let ready = Double(DispatchTime.now().uptimeNanoseconds - launch.start) / 1e6
                let samples: [BenchmarkSuite.Sample]
                let quality: [QualityResult]?
                let client = RuntimeClient()
                var counters: [BenchmarkRecord.SplashCounters] = []
                var residentBytes: UInt64?
                func observeMemory() async throws {
                    if let rss = server.child.residentBytes { residentBytes = max(residentBytes ?? 0, rss) }
                    if plan.engine == .splash {
                        counters.append(try await client.benchmarkCounters(server.profile, model: server.modelID))
                    }
                }
                try await observeMemory()
                if plan.track == .quick {
                    quality = nil
                    let stream = BenchmarkStream()
                    samples = try await BenchmarkSuite.measure(engine: plan.engine, port: server.profile.port, model: server.modelID,
                                                              family: metadata.family, context: plan.context, rounds: plan.rounds,
                                                              settings: plan.settings) { request in
                        guard server.child.running else { throw RuntimeError("Benchmark server exited during the run.") }
                        let response = try await stream.generate(request)
                        try await observeMemory()
                        return response
                    }
                } else {
                    samples = []
                    quality = try await QualitySuite.measure(plan: plan, model: server.modelID) { countOnly, body in
                        guard server.child.running else { throw RuntimeError("Quality server exited during the run.") }
                        let response = try await client.qualityRequest(server.profile, countOnly: countOnly, body: body)
                        if !countOnly { try await observeMemory() }
                        return response
                    }
                }
                let reportedBytes: UInt64?
                if let last = counters.last { reportedBytes = last.currentBytes }
                else {
                    let reported = await client.observe(server.profile)
                    guard reported.health == .ready else { throw RuntimeError("Benchmark server lost readiness.") }
                    reportedBytes = reported.memoryBytes
                }
                guard server.child.running else { throw RuntimeError("Benchmark server exited during the run.") }
                let after = try BenchmarkResources.sample()
                try after.check(baseline: before.swapBytes)
                return BenchmarkRecord(date: Date(), conditions: launch.conditions, engine: plan.engine, serverVersion: version, metadata: metadata,
                                       memory: launch.memory, before: before, after: after, reportedMemoryBytes: reportedBytes,
                                       readyMS: ready, samples: samples, splashCounters: counters.isEmpty ? nil : counters,
                                       quality: quality, executableSHA256: launch.executableSHA, sampledResidentBytes: residentBytes)
            }
            await launch.stop()
            return result
        } catch {
            await launch.stop()
            throw error
        }
    }

    static func guarded<T: Sendable>(baseline: UInt64,
                                     resources: @escaping @Sendable () throws -> BenchmarkResources = BenchmarkResources.sample,
                                     work: @escaping () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await work() }
            group.addTask {
                while true {
                    try await Task.sleep(for: .milliseconds(500))
                    try resources().check(baseline: baseline)
                }
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw CancellationError() }
            return result
        }
    }

    static func machine() -> String {
        var name = [CChar](repeating: 0, count: 128), count = name.count
        guard sysctlbyname("hw.model", &name, &count, nil, 0) == 0 else { return "unknown" }
        return String(cString: name)
    }
}

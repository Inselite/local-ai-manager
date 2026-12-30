import Foundation

/// A configuration is an observed set of knobs, not an invitation to synthesize a faster one.
enum BenchmarkRecommendation {
    enum Workload: String, CaseIterable, Encodable {
        case general, chat, coding, swift, python, tools, agent, json, invoices, documents, business
        case retrieval, quick, routing
        case intelligence, reasoning, multilingual

        var track: BenchmarkTrack {
            switch self {
            case .quick, .routing: return .quick
            case .retrieval: return .retrieval
            case .intelligence, .reasoning, .multilingual: return .intelligence
            default: return .quality
            }
        }

        // These three exercises use exactly the same prompts, execution gates,
        // fresh sessions and scoring in suites 3 and 5. Never substitute a Quick trace.
        func includes(_ suite: Int) -> Bool {
            suite == track.version || (suite == BenchmarkTrack.intelligence.version && [.coding, .swift, .python, .tools].contains(self))
        }
    }

    enum Priority: String, Encodable { case speed, memory }
    enum Preference: String, Encodable { case uncensored, neutral }

    struct Request: Encodable, Equatable {
        let workload: Workload
        let context: Int
        let priority: Priority
        let preference: Preference
        let tasks: [String]
        let engine: RuntimeID?
        let modelSHA256: String?

        init(_ name: String, options: [String: String] = [:]) throws {
            guard let workload = Workload(rawValue: name) else {
                throw RuntimeError("Choose a workload: " + Workload.allCases.map(\.rawValue).joined(separator: ", "))
            }
            let retrieval = workload == .retrieval
            guard let context = Int(options["--context"] ?? (retrieval ? "32768" : "2048")),
                  retrieval ? QualityRetrieval.targets.contains(context) : BenchmarkMemoryPlan.contexts.contains(context) else {
                throw RuntimeError(retrieval ? "Select an exact retrieval input: 8192, 32768 or 65536 tokens." : "Choose a context of 2048–67584 tokens.")
            }
            guard let priority = Priority(rawValue: options["--priority"] ?? "speed"),
                  let preference = Preference(rawValue: options["--prefer"] ?? "uncensored") else {
                throw RuntimeError("Choose --priority speed|memory and --prefer uncensored|neutral.")
            }
            if let id = options["--engine"], id != "auto" {
                guard let selected = RuntimeID(rawValue: id), [.splash, .llamaCPP, .ollama, .mlx, .rapidMLX].contains(selected) else {
                    throw RuntimeError("Choose --engine auto|splash|llama.cpp|ollama|mlx|rapid-mlx.")
                }
                engine = selected
            } else { engine = nil }
            if let digest = options["--model-sha256"], digest != "auto" {
                guard digest.utf8.count == 64, digest.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
                    throw RuntimeError("Specify a complete model SHA-256 from benchmark history or auto.")
                }
                modelSHA256 = digest.lowercased()
            } else { modelSHA256 = nil }
            self.workload = workload
            self.context = context
            self.priority = priority
            self.preference = preference
            switch workload {
            case .general: tasks = ["invoiceSchema", "invoiceNL", "documentNL", "tools", "conversation", "swift", "python"]
            case .chat: tasks = ["conversation"]
            case .coding: tasks = ["swift", "python"]
            case .swift, .python, .tools, .routing: tasks = [name]
            case .agent: tasks = ["tools", "conversation"]
            case .json: tasks = ["invoiceSchema"]
            case .invoices: tasks = ["invoiceSchema", "invoiceNL"]
            case .documents: tasks = ["documentNL"]
            case .business: tasks = ["invoiceSchema", "invoiceNL", "documentNL"]
            case .retrieval: tasks = ["retrieval\(context)"]
            case .quick: tasks = BenchmarkSuite.Workload.allCases.map(\.rawValue)
            case .intelligence: tasks = IntelligenceSuite.tasks
            case .reasoning: tasks = IntelligenceSuite.reasoning
            case .multilingual: tasks = IntelligenceSuite.languages
            }
        }
    }

    /// Pool repeat measurements, even when run lengths differ. Never pool across builds,
    /// hardware, sampling policies, expert/loop budgets, quantizations or draft identities.
    struct Configuration: Hashable, Encodable {
        let engine: RuntimeID
        let serverVersion: String?
        let executableSHA256: String?
        let machine: String
        let physicalBytes: UInt64
        let os: String
        let modelSHA256: String
        let draftSHA256: String?
        let variant: BenchmarkVariant
        let context: Int
        let memoryMode: BenchmarkMemoryMode
        let expertCacheMiB: Int?
        let loopOverride: Int?
        let settings: BenchmarkSuite.Settings?

        init(_ record: BenchmarkRecord) {
            let c = record.conditions
            engine = record.engine
            serverVersion = record.serverVersion
            executableSHA256 = record.executableSHA256
            machine = c.machine
            physicalBytes = c.physicalBytes
            os = c.os
            modelSHA256 = c.modelSHA256
            draftSHA256 = c.draftSHA256
            variant = c.variant
            context = c.context
            memoryMode = c.memoryMode ?? .standard
            expertCacheMiB = c.expertCacheMiB
            loopOverride = c.loopOverride
            settings = c.settings
        }
    }

    struct Option: Encodable {
        let configuration: Configuration
        let family: String
        let architecture: BenchmarkArchitecture
        let quantization: String
        let lastMeasured: Date
        let evidence: Evidence
        let observedBytes: UInt64
        var model: String?
        var draft: String?
        var estimatedBytes: UInt64?
        var requiredBytes: UInt64?
        var shortfallBytes: UInt64?
        var exclusions: [String] = []
    }

    struct Report: Encodable {
        let request: Request
        let suite: Int
        let budgetBytes: UInt64
        let reserveBytes: UInt64
        let pauseReason: String?
        let recommendation: Option?
        let alternatives: [Option]
        let excluded: [Option]
        let detectedWithoutSuite: [RuntimeID]
        let explanation: String
    }

    static func current(_ request: Request, records: [BenchmarkRecord]) async throws -> Report {
        let relevant = records.filter { request.workload.includes($0.conditions.suite) }
        let inventory = try await BenchmarkInventory.discover(relevant)
        // Inventory can take time. Take exactly one fresh system snapshot for the entire ranking.
        return try rank(request, records: relevant, inventory: inventory, system: BenchmarkResources.sample(),
                        machine: BenchmarkCommand.machine(), os: ProcessInfo.processInfo.operatingSystemVersionString)
    }

    static func rank(_ request: Request, records: [BenchmarkRecord], inventory: BenchmarkInventory,
                     system: BenchmarkResources, machine: String, os: String) throws -> Report {
        let track = request.workload.track
        let matching = records.filter { request.workload.includes($0.conditions.suite) }
        let groups = Dictionary(grouping: matching, by: Configuration.init)
        var choices: [Option] = [], excluded: [Option] = []
        var seen: Set<Configuration> = []
        // Iterate in history order rather than dictionary order, including for otherwise exact ties.
        for record in matching {
            try Task.checkCancellation()
            let config = Configuration(record)
            guard seen.insert(config).inserted, let runs = groups[config] else { continue }
            let evidence = Evidence(request, runs: runs)
            let peak = runs.reduce(UInt64(0)) { max($0, $1.observedBytes ?? 0) }
            let metadata = record.metadata
            var option = Option(configuration: config, family: metadata.family, architecture: metadata.architecture,
                                quantization: metadata.quantization, lastMeasured: runs.map(\.date).max() ?? record.date,
                                evidence: evidence, observedBytes: peak)
            if !evidence.problems.isEmpty { option.exclusions += evidence.problems }
            if let engine = request.engine, config.engine != engine { option.exclusions.append("Different engine requested.") }
            if let sha = request.modelSHA256, config.modelSHA256 != sha { option.exclusions.append("Different checkpoint requested.") }
            if machine == "unknown" || config.machine != machine || config.os != os || config.physicalBytes != system.physicalBytes {
                option.exclusions.append("Measured on a different or unidentified Mac, RAM size or OS build.")
            }
            if let runtime = inventory.runtimes[.init(record)] {
                if !runtime.matches(record) { option.exclusions.append("Installed build differs or cannot be verified. Rebenchmark the installed launcher.") }
            } else { option.exclusions.append("No usable installed benchmark launcher for \(config.engine.rawValue).") }
            if let pause = system.pauseReason { option.exclusions.append(pause) }
            if config.context < request.context { option.exclusions.append("Tested window is smaller than the request.") }
            do {
                let estimate = try assess(&option, track: track, runs: runs, inventory: inventory, system: system)
                option.estimatedBytes = estimate
                let required = max(estimate, peak)
                option.requiredBytes = required
                if required > system.budgetBytes {
                    option.shortfallBytes = required - system.budgetBytes
                    option.exclusions.append("Insufficient memory after the system reserve.")
                }
            } catch let error as RuntimeError { option.exclusions.append(error.message) }
            if option.exclusions.isEmpty { choices.append(option) } else { excluded.append(option) }
        }
        func cost(_ option: Option) -> Double {
            if request.priority == .memory { return Double(option.requiredBytes ?? UInt64.max) }
            return option.evidence.medianRoundMS ?? .infinity
        }
        let best = choices.map(cost).min() ?? .infinity
        func preferred(_ option: Option) -> Bool {
            request.preference == .uncensored && option.configuration.variant.preferred && cost(option) <= best * 1.10
        }
        choices.sort { lhs, rhs in
            if preferred(lhs) != preferred(rhs) { return preferred(lhs) }
            if cost(lhs) != cost(rhs) { return cost(lhs) < cost(rhs) }
            if lhs.evidence.rounds != rhs.evidence.rounds { return lhs.evidence.rounds > rhs.evidence.rounds }
            if lhs.lastMeasured != rhs.lastMeasured { return lhs.lastMeasured > rhs.lastMeasured }
            return lhs.configuration.modelSHA256 < rhs.configuration.modelSHA256
        }
        let explanation: String
        if let winner = choices.first {
            let metric = request.priority == .memory ? "required memory" : "median task time"
            var reason = "All requested checks passed. "
            reason += preferred(winner) ? "Best labeled variant within 10% of the lowest eligible \(metric)." : "Lowest eligible \(metric)."
            if winner.evidence.rounds == 1 { reason += " Preliminary: one measured round." }
            explanation = reason
        } else if matching.isEmpty {
            explanation = "No measurements for this workload. Run --suite \(track.rawValue) first."
        } else {
            explanation = system.pauseReason ?? "No measured configuration qualifies now. See exclusions; no settings were changed."
        }
        let missing = inventory.detected.subtracting(matching.map(\.engine)).sorted { $0.rawValue < $1.rawValue }
        return Report(request: request, suite: track.version, budgetBytes: system.budgetBytes, reserveBytes: system.reserveBytes,
                      pauseReason: system.pauseReason, recommendation: choices.first, alternatives: Array(choices.dropFirst()),
                      excluded: excluded, detectedWithoutSuite: missing, explanation: explanation)
    }

    private static func assess(_ option: inout Option, track: BenchmarkTrack, runs: [BenchmarkRecord],
                               inventory: BenchmarkInventory, system: BenchmarkResources) throws -> UInt64 {
        let c = option.configuration
        guard let asset = inventory.models[c.modelSHA256]?.first(where: {
            $0.directory == [.mlx, .rapidMLX].contains(c.engine) && $0.metadata.variant == c.variant
        }) else { throw RuntimeError("Measured weights unavailable or changed in the local cache.") }
        option.model = asset.label
        let model = try asset.metadata.selectingLoops(c.loopOverride)
        guard runs.allSatisfy({ run in
            let old = run.metadata
            return old.family == model.family && old.architecture == model.architecture && old.quantization == model.quantization &&
                old.weightBytes == model.weightBytes && old.variant == model.variant && old.loops == model.loops
        }) else { throw RuntimeError("Local checkpoint metadata no longer matches the measurements.") }
        guard let settings = c.settings, BenchmarkMemoryPlan.contexts.contains(c.context),
              [.ollama, .mlx, .rapidMLX, .llamaCPP, .splash].contains(c.engine), c.memoryMode.supports(c.engine),
              (c.memoryMode == .streamed) == (c.expertCacheMiB != nil), c.loopOverride == nil || c.engine == .llamaCPP,
              (c.engine == .splash) == (c.draftSHA256 != nil),
              track == .quick || ([.llamaCPP, .splash].contains(c.engine) && settings.prefix == .shared) else {
            throw RuntimeError("Unsupported or incomplete measured configuration.")
        }
        try settings.validate(engine: c.engine, family: model.family, context: c.context, track: track)
        guard track == .retrieval ? c.context >= 65_536 + settings.maxTokens : c.context <= 16_384 else {
            throw RuntimeError("Window does not match the measured suite.")
        }
        var draftBytes: UInt64?
        if let sha = c.draftSHA256 {
            guard let draft = inventory.drafts[sha] else { throw RuntimeError("Matching DFlash2 draft unavailable or changed.") }
            option.draft = draft.label
            draftBytes = draft.bytes
        }
        if let option = settings.enhancement {
            guard c.loopOverride == nil else { throw RuntimeError("Conflicting loop settings.") }
            try option.validate(engine: c.engine, metadata: model, model: asset.selection.source,
                                draft: c.draftSHA256.flatMap { inventory.drafts[$0]?.selection.source })
            if let passes = option.loop.passes { _ = try LoopAdapterStore().verify(passes) }
        }
        let plan = try BenchmarkMemoryPlan(model, engine: c.engine, context: c.context, system: system,
                                           draftBytes: draftBytes, expertMiB: c.expertCacheMiB ?? BenchmarkMemoryPlan.defaultExpertMiB,
                                           enhancement: settings.enhancement)
        guard let choice = plan.advice.choices.first(where: { $0.mode == c.memoryMode }) else {
            throw RuntimeError("Measured memory mode is not supported for these weights.")
        }
        return choice.estimatedBytes
    }
}

import Foundation

enum BenchmarkMemoryMode: String, Codable, Sendable {
    case standard, mapped, streamed, resident

    func supports(_ engine: RuntimeID) -> Bool {
        switch self {
        case .standard: return true
        case .mapped: return engine == .llamaCPP
        case .streamed, .resident: return engine == .splash
        }
    }
}

/// A recommendation is not permission to change benchmark conditions. Admission
/// checks the exact requested mode and context against a fresh snapshot.
struct BenchmarkMemoryPlan {
    static let contexts = 2_048...67_584 // 64 Ki tokens of input plus up to 2048 output tokens
    static let defaultExpertMiB = 4096
    static let expertRange = 1024...16384

    enum Decision: String, Encodable {
        case fits, reduceContext, mappedWeights, streamExperts, residentExperts, closeApps, insufficientMemory
        case waitForSystem, draftRequired, contextTooSmall
    }

    struct Choice: Encodable {
        let mode: BenchmarkMemoryMode
        let estimatedBytes: UInt64
        let shortfallBytes: UInt64
        let minimumContextBytes: UInt64
        let fittingContext: Int?
        let arguments: [String]
        let note: String
    }

    struct Advice: Encodable {
        let decision: Decision
        let message: String
        let choices: [Choice]
        var suggestedMode: BenchmarkMemoryMode?
        var suggestedContext: Int?
    }

    let standard: BenchmarkMemory
    let advice: Advice
    private let system: BenchmarkResources
    var budgetBytes: UInt64 { system.budgetBytes }

    init(_ model: BenchmarkMetadata, engine: RuntimeID, context: Int, system: BenchmarkResources,
         draftBytes: UInt64? = nil, expertMiB: Int = Self.defaultExpertMiB, enhancement: ModelEnhancement? = nil) throws {
        self.system = system
        guard context > 0, context <= Self.contexts.upperBound else { throw RuntimeError("Invalid benchmark context.") }
        try enhancement?.validateEngine(engine)
        var geometry = model
        // A Qwen loop repeats layers 12–27, not the entire network. Budget all
        // passes even for adaptive exit; don't assume quantized KV savings.
        if let enhancement, enhancement.loop != .off {
            guard BenchmarkSuite.isQwen4(model.family), (model.layers ?? 0) >= 40 else { throw RuntimeError("Looping requires Qwen4-35B-A3B.") }
            geometry.loops = enhancement.loop.passes ?? 3
            geometry.repeatedAttentionLayers = min(16, model.attentionLayers ?? 16)
        }
        let base = try BenchmarkInspector.memory(geometry, engine: engine, context: context)
        let extra = engine == .splash ? draftBytes : nil
        var overhead: UInt64 = 0
        if let enhancement {
            if enhancement.loop != .off { overhead = UInt64(32 + 128 * ((enhancement.loop.passes ?? 3) - 1)) << 20 }
            if enhancement.speculation == .mtp { overhead += 512 << 20 }
        }
        let (subtotal, overflow) = base.estimatedBytes.addingReportingOverflow(extra ?? 0)
        let (total, exceeded) = subtotal.addingReportingOverflow(overhead)
        guard !overflow, !exceeded, let kv = base.kvBytes else { throw RuntimeError("Invalid memory estimate.") }
        var assumptions = base.assumptions
        if let enhancement {
            assumptions.append(enhancement.label + ". Budget full precision KV; no compression discount. Additional loop/state or MTP allowance: \(overhead >> 20) MiB.")
        }
        if engine == .splash {
            assumptions.append(extra.map { "Includes \($0) bytes of draft weights." } ?? "Lower bound only: the required draft is not included.")
        }
        standard = BenchmarkMemory(estimatedBytes: total, assumptions: assumptions, kvBytes: kv)
        let budget = system.budgetBytes
        let perToken = kv / UInt64(context)
        // MLX-LM has no enforced context flag. Do not promise savings from a client-side limit.
        let minimum = [.mlx, .rapidMLX].contains(engine) ? context : min(context, Self.contexts.lowerBound)
        func choice(_ mode: BenchmarkMemoryMode, saved: UInt64, args: [String], note: String) -> Choice {
            let estimate = total - saved
            let floor = estimate - perToken * UInt64(context - minimum)
            var fitting: Int?
            if floor <= budget && Self.contexts.contains(context) {
                if estimate <= budget { fitting = context }
                else {
                    // The preceding inequalities bound this quotient by context - minimum.
                    let available = minimum + Int((budget - floor) / perToken)
                    fitting = available / 256 * 256
                }
            }
            return Choice(mode: mode, estimatedBytes: estimate, shortfallBytes: estimate - min(budget, estimate),
                          minimumContextBytes: floor, fittingContext: fitting, arguments: args, note: note)
        }
        var options = [choice(.standard, saved: 0, args: [], note: "Engine defaults; budget all weights, including every expert.")]
        let table = model.embeddingTableBytes ?? 0
        let experts = model.routedExpertBytes ?? 0
        guard table <= model.weightBytes, experts <= model.weightBytes - table else {
            throw RuntimeError("Offloadable tensor sizes exceed the model size.")
        }
        // llama.cpp b13368 marks Qwen4 per_layer_token_embd.weight for lazy row reads.
        // Generic mmap and CPU placement alone do not reduce unified memory requirements.
        let mappedAllowance: UInt64 = 1 << 30
        if engine == .llamaCPP, model.family == "qwen4exp", table > mappedAllowance {
            options.append(choice(.mapped, saved: table - mappedAllowance,
                                  args: ["--load-mode", "mmap", "--lazy-mode", "on"],
                                  note: "Lazy Qwen4 embedding rows; allow 1 GiB for hot pages, not a hard cap. Requires llama.cpp lazy-mode support."))
        }
        // Splash 1.8.1 fixes both stores by byte count. Keep the original workspace
        // allowance even for streamed weights. Its Metal ceiling is not a process RSS cap.
        guard Self.expertRange.contains(expertMiB) else { throw RuntimeError("Expert cache must be 1024–16384 MiB.") }
        let expertStore = UInt64(expertMiB) << 20, tableStore: UInt64 = 256 << 20
        if engine == .splash, [.moe, .hybridMoE].contains(model.architecture), experts > 0 {
            // Vary the routed store independently from the embedding table. Auto
            // placement cannot establish that every expert actually stayed in RAM.
            let tableSavings = table - min(table, tableStore)
            func splash(_ mode: BenchmarkMemoryMode, saving: UInt64, store: String, description: String) -> Choice {
                var args = ["--expert-memory", store]
                var note = description
                if tableSavings > 0 {
                    args += ["--ple-memory", String(tableStore), "--ple-file-cache", "off"]
                    note += " Stream embedding rows through a 256 MiB cache."
                }
                let saved = saving + tableSavings
                args += ["--max-memory", String(total - saved)]
                return choice(mode, saved: saved, args: args,
                              note: note + " Splash may reject an unsupported format or a cache below its minimum.")
            }
            options.append(splash(.resident, saving: 0, store: "off", description: "Keep all routed experts resident."))
            if experts > expertStore {
                options.append(splash(.streamed, saving: experts - expertStore, store: String(expertStore),
                                      description: "Stream routed experts through a \(expertMiB) MiB store."))
            }
        }
        advice = Self.recommend(options, system: system, context: context, missingDraft: engine == .splash && extra == nil,
                                expertMiB: expertMiB)
    }

    private static func recommend(_ choices: [Choice], system: BenchmarkResources, context: Int, missingDraft: Bool, expertMiB: Int) -> Advice {
        func unavailable(_ reason: Decision, _ message: String) -> Advice {
            Advice(decision: reason, message: message, choices: choices)
        }
        if let reason = system.pauseReason { return unavailable(.waitForSystem, reason) }
        if context < contexts.lowerBound { return unavailable(.contextTooSmall, "The model window is smaller than the benchmark minimum.") }
        if missingDraft { return unavailable(.draftRequired, "Supply --draft with the local DFlash2 directory. Estimates exclude the draft.") }
        // Preserve requested capacity first, and prefer default settings at equal capacity.
        if let best = choices.first(where: { $0.fittingContext == context }) ?? choices.max(by: { ($0.fittingContext ?? 0) < ($1.fittingContext ?? 0) }),
           let tokens = best.fittingContext {
            let decision: Decision
            switch best.mode {
            case .standard: decision = tokens == context ? .fits : .reduceContext
            case .mapped: decision = .mappedWeights
            case .streamed: decision = .streamExperts
            case .resident: decision = .residentExperts
            }
            let cache = best.mode == .streamed ? " --expert-cache-mib \(expertMiB)" : ""
            let message = decision == .fits ? "Fits with the system reserve." : "Try --memory \(best.mode.rawValue)\(cache) --context \(tokens). \(best.note)"
            return Advice(decision: decision, message: message, choices: choices, suggestedMode: best.mode, suggestedContext: tokens)
        }
        guard let smallest = choices.min(by: { $0.minimumContextBytes < $1.minimumContextBytes }) else {
            return unavailable(.insufficientMemory, "No supported memory configuration.")
        }
        let ceiling = system.physicalBytes - min(system.physicalBytes, system.reserveBytes)
        if smallest.minimumContextBytes > ceiling {
            return unavailable(.insufficientMemory, "Even the smallest supported configuration exceeds physical memory after reserve. Choose smaller weights.")
        }
        let gap = smallest.minimumContextBytes - system.budgetBytes
        return unavailable(.closeApps, "Free at least \(format(gap)) more for \(smallest.mode.rawValue) mode at minimum context, then inspect again.")
    }

    private static func format(_ bytes: UInt64) -> String {
        String(format: "%.2f GiB", ceil(Double(bytes) / 1_073_741_824 * 100) / 100)
    }

    struct Admission {
        let memory: BenchmarkMemory
        let arguments: [String]

        fileprivate init(_ memory: BenchmarkMemory, arguments: [String]) {
            self.memory = memory
            self.arguments = arguments
        }
    }

    func admit(_ mode: BenchmarkMemoryMode) throws -> Admission {
        try system.check()
        guard let selection = advice.choices.first(where: { $0.mode == mode }) else {
            throw RuntimeError("No supported \(mode.rawValue) configuration for these weights and engine.")
        }
        guard advice.decision != .draftRequired, advice.decision != .contextTooSmall else { throw RuntimeError(advice.message) }
        guard selection.shortfallBytes == 0 else {
            throw RuntimeError("Requested settings need \(Self.format(selection.shortfallBytes)) more after reserve. \(advice.message) No sessions were unloaded.",
                               shortfallBytes: selection.shortfallBytes)
        }
        if mode == .standard { return Admission(standard, arguments: []) }
        var notes = standard.assumptions
        notes.append("Adjustment to the all-resident baseline: " + selection.note)
        let memory = BenchmarkMemory(estimatedBytes: selection.estimatedBytes, assumptions: notes, kvBytes: standard.kvBytes)
        return Admission(memory, arguments: selection.arguments)
    }
}

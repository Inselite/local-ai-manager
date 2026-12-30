import Foundation

/// Ref is the exact Ollama tag, GGUF snapshot link or MLX directory. Names
/// are presentation only. A stale picker cannot silently switch model copies.
struct EnhancementSource: Identifiable, Sendable {
    let key: String
    let id: String
    let name: String
    let ref: String
    let model: BenchmarkModel
    let metadata: BenchmarkMetadata
    let rapid: RapidTuning?
    let engines: [RuntimeID]
    let draft: String?
    let identity: [String: Double]

    static func discover(_ library: [LibraryModel], installations: [RuntimeInstallation]) throws -> [Self] {
        let splash = installations.contains { $0.engine == .splash && FileManager.default.fileExists(atPath: $0.path + "/release.json") && !EngineScanner.isNewer("1.9.3", than: $0.version ?? "0") }
        let llama = installations.contains { $0.llamaBuild == .standard }
        let rapid = installations.contains { $0.engine == .rapidMLX && $0.executable?.hasSuffix("/rapid-mlx") == true && !EngineScanner.isNewer("1.2.5", than: $0.version ?? "0") }
        let draft = LibraryScanner.newestSnapshot(repoDir: LibraryScanner.repoDir("incoai/Qwen4-35B-A3B-DFlash2"))
        var result: [Self] = []
        for entry in library {
            for copy in entry.instances {
                try Task.checkCancellation()
                let ref: String
                if copy.backend == .mlx && copy.rapidCompatible && rapid { ref = copy.ref }
                else if copy.backend == .ollama { ref = copy.ref }
                else if let path = copy.ggufPath { ref = path }
                else { continue }
                guard let model = try? BenchmarkModel.select(ref),
                      let meta = try? BenchmarkInspector.inspect(url: model.source, displayName: model.label) else { continue }
                var engines: [RuntimeID] = []
                var capabilities: RapidTuning?
                if model.directory {
                    guard rapid, !meta.family.contains("embedding"), !meta.family.hasSuffix("_mtp"),
                          let support = try? RapidTuning.inspect(model.source) else { continue }
                    capabilities = support
                    engines.append(.rapidMLX)
                } else if meta.isQwen4GGUF {
                    if splash { engines.append(.splash) }
                    if llama { engines.append(.llamaCPP) }
                }
                guard !engines.isEmpty else { continue }
                result.append(Self(key: entry.key, id: copy.id, name: "\(entry.name) · \(copy.place)", ref: ref,
                                   model: model, metadata: meta, rapid: capabilities, engines: engines,
                                   draft: model.directory ? nil : draft, identity: copy.files))
            }
        }
        return result.sorted { a, b in
            if a.metadata.isQwen4GGUF != b.metadata.isQwen4GGUF { return a.metadata.isQwen4GGUF }
            if a.metadata.variant.preferred != b.metadata.variant.preferred { return a.metadata.variant.preferred }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    @MainActor func requireCurrent(_ app: AppDelegate) throws {
        guard let entry = app.model.library?.models.first(where: { $0.key == key }),
              entry.instances.contains(where: { $0.id == id && $0.files == identity && ($0.ggufPath ?? $0.ref) == ref }) else {
            throw RuntimeError("The library changed. Reopen Enhancements and review the selected copy.")
        }
        guard !app.liveKeys().contains(key) else { throw RuntimeError("This checkpoint is already in use. Stop it before testing a different configuration.") }
    }
}

struct EnhancementSelection: Equatable {
    var engine: RuntimeID = .splash
    var loop: ModelEnhancement.Loop = .off
    var spec: ModelEnhancement.Speculation = .dflash2
    var kv: ModelEnhancement.KV = .auto
    var thinking: BenchmarkSuite.Thinking = .off
    var memory: BenchmarkMemoryMode = .standard
    var expertMiB = 3072
    var context = 4096
    var output = 512
    var draft: String?
    var track: BenchmarkTrack = .quick
    var rounds = 1

    enum Comparison { case single, baseline, loops }

    func permitsSweep(_ source: EnhancementSource) -> Bool {
        loops(source).contains(.three) && spec != .mtp
    }

    func trials(_ comparison: Comparison) -> [Self] {
        switch comparison {
        case .single: return [self]
        case .baseline: return [baseline, self]
        case .loops:
            return [ModelEnhancement.Loop.off, .two, .three].map { mode in
                var value = self
                value.loop = mode
                return value
            }
        }
    }

    init() {}
    init(_ source: EnhancementSource, engine: RuntimeID) {
        self.engine = engine
        spec = engine == .splash ? .dflash2 : .off
        if engine == .splash {
            draft = source.draft
            if (source.metadata.routedExpertBytes ?? 0) > UInt64(expertMiB) << 20 { memory = .streamed }
        }
    }

    func loops(_ source: EnhancementSource) -> [ModelEnhancement.Loop] {
        if engine == .splash { return [.off, .two, .three] }
        guard engine == .rapidMLX, source.rapid?.supportsLoops == true else { return [.off] }
        return source.rapid?.supportsAdaptive == true ? [.off, .two, .three, .adaptive] : [.off, .two, .three]
    }

    func speculation(_ source: EnhancementSource) -> [ModelEnhancement.Speculation] {
        if engine == .splash { return [.dflash2] }
        guard loop == .off else { return [.off] }
        if engine == .llamaCPP ? source.metadata.hasNextTokenHead == true : source.rapid?.supportsMTP == true { return [.off, .mtp] }
        return [.off]
    }

    func cacheOptions(_ source: EnhancementSource) -> [ModelEnhancement.KV] {
        switch engine {
        case .splash: return [.auto, .int8, .bf16, .nvfp4]
        case .rapidMLX where source.rapid?.supportsQuantizedKV == true: return [.auto, .bf16, .int8, .int4]
        default: return [.auto, .bf16]
        }
    }

    func policy(_ source: EnhancementSource) throws -> ModelEnhancement {
        guard source.engines.contains(engine), loops(source).contains(loop), speculation(source).contains(spec),
              cacheOptions(source).contains(kv), memory.supports(engine) else { throw RuntimeError("The selected options are not compatible.") }
        let digest = try loop.passes.map(LoopAdapterStore.digest) ?? (loop == .adaptive ? source.rapid?.adaptiveDigest : nil)
        let option = ModelEnhancement(loop: loop, speculation: spec, kv: kv, adapterSHA256: digest)
        try option.validateEngine(engine)
        return option
    }

    func estimate(_ source: EnhancementSource) throws -> BenchmarkMemoryPlan {
        let option = try policy(source)
        let folder = draft.map { URL(fileURLWithPath: $0) }
        try option.validate(engine: engine, metadata: source.metadata, model: source.model.source, draft: folder)
        let draftSize = try folder.map(BenchmarkCommand.draftSize)
        return try BenchmarkMemoryPlan(source.metadata, engine: engine, context: context, system: BenchmarkResources.sample(),
                                       draftBytes: draftSize, expertMiB: expertMiB, enhancement: option)
    }

    var baseline: Self {
        var value = self
        value.loop = .off
        if engine != .splash { value.spec = .off }
        value.kv = .auto
        return value
    }

    // Only loop, speculation and cache format may vary between the two arms.
    static func matched(_ first: BenchmarkRecord, _ second: BenchmarkRecord) -> Bool {
        var a = first.conditions, b = second.conditions
        a.settings?.enhancement = nil
        b.settings?.enhancement = nil
        return a == b && first.metadata == second.metadata && first.engine == second.engine &&
            first.serverVersion == second.serverVersion && first.executableSHA256 == second.executableSHA256
    }

    // A loop sweep holds the KV format and speculation policy fixed too.
    static func matchedLoops(_ first: BenchmarkRecord, _ second: BenchmarkRecord) -> Bool {
        guard let a = first.conditions.settings?.enhancement, let b = second.conditions.settings?.enhancement,
              a.loop != .adaptive, b.loop != .adaptive, a.kv == b.kv, a.speculation == b.speculation,
              (try? a.validateEngine(first.engine)) != nil, (try? b.validateEngine(second.engine)) != nil else { return false }
        return matched(first, second)
    }

    func plan(_ source: EnhancementSource) throws -> BenchmarkCommand.Plan {
        var args = [engine.rawValue, source.ref, "--suite", track.rawValue, "--rounds", String(rounds),
                    "--context", String(context), "--max-tokens", String(output), "--thinking", thinking.rawValue,
                    "--qwen-loop", loop.rawValue, "--speculation", spec.rawValue, "--kv-format", kv.rawValue,
                    "--memory", memory.rawValue]
        if memory == .streamed { args += ["--expert-cache-mib", String(expertMiB)] }
        if let draft { args += ["--draft", draft] }
        let plan = try BenchmarkCommand.Plan(args)
        guard plan.model.source == source.model.source, plan.model.expectedSHA == source.model.expectedSHA,
              plan.settings.enhancement == (try policy(source)),
              try BenchmarkInspector.inspect(url: plan.model.source, displayName: plan.model.label) == source.metadata else {
            throw RuntimeError("The selected checkpoint changed. Reopen Enhancements.")
        }
        try plan.settings.validate(engine: engine, family: source.metadata.family, context: context, track: plan.track)
        _ = try estimate(source).admit(memory)
        if let passes = loop.passes { _ = try LoopAdapterStore().verify(passes) }
        return plan
    }
}

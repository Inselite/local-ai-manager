import Foundation

enum RecommendationChecks {
    private typealias Selector = BenchmarkRecommendation
    private static let ample = BenchmarkResources(physicalBytes: 64 << 30, reclaimableEstimate: 44 << 30,
                                                   swapBytes: 0, pressure: 1, thermal: 0)
    private static let stock = BenchmarkMetadata(family: "qwen4exp", architecture: .hybridMoE, variant: .unspecified,
                                                  quantization: "Q4_K_M", weightBytes: 9 << 30, layers: 32, kvHeads: 2, headDimension: 128)
    private static let preferred = BenchmarkMetadata(family: "qwen4exp", architecture: .hybridMoE, variant: .uncensored,
                                                      quantization: "Q4_K_M", weightBytes: 14 << 30, layers: 32, kvHeads: 2,
                                                      headDimension: 128, routedExpertBytes: 10 << 30)

    private static func trial(_ id: String, _ model: BenchmarkMetadata, tasks: [QualityResult],
                              engine: RuntimeID = .llamaCPP, track: BenchmarkTrack = .quality, rounds: Int = 1,
                              cache: Int? = nil, loops: Int? = nil, samples: [BenchmarkSuite.Sample] = [],
                              settings: BenchmarkSuite.Settings = .init()) -> BenchmarkRecord {
        let conditions = BenchmarkRecord.Conditions(suite: track.version, modelSHA256: id,
            draftSHA256: engine == .splash ? "draft" : nil, variant: model.variant,
            context: track == .retrieval ? 67_584 : 4096, rounds: rounds, machine: "Mac", physicalBytes: ample.physicalBytes,
            os: "OS", memoryMode: cache == nil ? nil : .streamed, expertCacheMiB: cache, settings: settings, loopOverride: loops)
        return BenchmarkRecord(date: Date(timeIntervalSince1970: 2_000_000_000), conditions: conditions, engine: engine,
            serverVersion: "measured", metadata: model, memory: .init(estimatedBytes: 1, assumptions: []), before: ample,
            after: ample, reportedMemoryBytes: nil, readyMS: 1, samples: samples, quality: track == .quick ? nil : tasks)
    }

    private static func exercise(_ task: String, ms: Double = 100, result: QualityVerdict.Outcome = .passed,
                                 round: Int = 1, target: Int? = nil, prompt: Int? = nil) -> QualityResult {
        let step = QualityStep(elapsedMS: ms, promptTokens: prompt ?? target ?? 100, completionTokens: 10, cachedTokens: 0)
        let checks = target != nil ? 3 : (["swift", "python"].contains(task) ? 22 : 1)
        return QualityResult(task: task, round: round, verdict: .init(result, total: checks), steps: [step], wallMS: ms, targetTokens: target)
    }

    static func run(home: String) async throws {
        var inventory = BenchmarkInventory()
        inventory.runtimes = [.standard(.llamaCPP): .init(version: "measured"), .standard(.splash): .init(version: "measured")]
        func selection(_ label: String, directory: Bool = false) -> BenchmarkModel {
            BenchmarkModel(source: URL(fileURLWithPath: home + "/" + label), label: label, expectedSHA: nil, directory: directory)
        }
        inventory.models = ["a": [.init(selection: selection("stock"), metadata: stock)],
                            "b": [.init(selection: selection("preferred"), metadata: preferred)]]
        func rank(_ runs: [BenchmarkRecord], _ workload: String = "swift", _ options: [String: String] = [:],
                  system: BenchmarkResources = ample, machine: String = "Mac") throws -> Selector.Report {
            try Selector.rank(.init(workload, options: options), records: runs, inventory: inventory, system: system, machine: machine, os: "OS")
        }
        let a = trial("a", stock, tasks: [exercise("swift")])
        let b = trial("b", preferred, tasks: [exercise("swift", ms: 110)])
        let slow = trial("b", preferred, tasks: [exercise("swift", ms: 111)])
        let failed = trial("b", preferred, tasks: [exercise("swift", ms: 5, result: .wrongAnswer)])
        let close = try rank([a, b]), neutral = try rank([a, b], "swift", ["--prefer": "neutral"])
        let low = try rank([a, b], "swift", ["--priority": "memory"]), distant = try rank([slow, a])
        precondition(close.recommendation?.model == "preferred" && close.alternatives.first?.model == "stock")
        precondition(neutral.recommendation?.model == "stock" && low.recommendation?.model == "stock" && distant.recommendation?.model == "stock")
        let repeated = trial("b", preferred, tasks: [exercise("swift", ms: 2), exercise("swift", ms: 3, round: 2)], rounds: 2)
        let mixed = try rank([repeated, failed, a])
        precondition(mixed.recommendation?.model == "stock" && mixed.excluded.first?.evidence.passed == 2 && mixed.excluded.first?.evidence.expected == 3)
        let code = try rank([a, b], "coding"), short = try rank([a], "swift", ["--context": "8192"])
        let other = try rank([a], machine: "other"), incomplete = try rank([trial("a", stock, tasks: [exercise("swift"), exercise("swift")])])
        precondition([code, short, other, incomplete].allSatisfy { $0.recommendation == nil && !$0.excluded.isEmpty })
        let cold = BenchmarkResources(physicalBytes: 64 << 30, reclaimableEstimate: 16 << 30, swapBytes: 0, pressure: 1, thermal: 0)
        let small = try rank([a, b], system: cold)
        precondition(small.recommendation?.model == "stock" && (small.excluded.first?.shortfallBytes ?? 0) > 0)
        var measured = a
        measured.splashCounters = [.init(currentBytes: nil, peakBytes: 25 << 30, expertCapBytes: nil, weightsReadBytes: nil,
                                         reusedTokens: nil, decodeTokens: nil, decodeMS: nil)]
        let peak = try rank([measured], system: cold)
        precondition(peak.recommendation == nil && peak.excluded.first?.shortfallBytes == 13 << 30)
        for (pressure, thermal) in [(Int32(2), 0), (Int32(1), 2)] {
            let paused = try rank([a], system: .init(physicalBytes: 64 << 30, reclaimableEstimate: 48 << 30,
                                                        swapBytes: 0, pressure: pressure, thermal: thermal))
            precondition(paused.recommendation == nil && paused.pauseReason != nil)
        }
        let streamed = trial("b", preferred, tasks: [exercise("swift")], engine: .splash, cache: 2048)
        let noDraft = try rank([streamed])
        precondition(noDraft.recommendation == nil && noDraft.excluded[0].exclusions.contains { $0.contains("draft") })
        inventory.drafts["draft"] = .init(selection: selection("draft", directory: true), bytes: 1 << 30)
        let large = trial("b", preferred, tasks: [exercise("swift", ms: 2)], engine: .splash, cache: 8192)
        let fit = try rank([streamed, large], system: cold)
        precondition(fit.recommendation?.configuration.expertCacheMiB == 2048 && fit.excluded[0].configuration.expertCacheMiB == 8192)
        let pinned = try rank([streamed, a], "swift", ["--engine": "splash"])
        let plan = try BenchmarkCommand.Plan(measured: pinned.recommendation!, inventory: inventory, track: .quality)
        precondition(plan.model.label == "preferred" && plan.draft?.label == "draft" && plan.memoryMode == .streamed &&
                     plan.expertMiB == 2048 && plan.context == 4096 && plan.engine == .splash && pinned.alternatives.isEmpty)
        let notMeasured = try rank([a], "swift", ["--engine": "splash"])
        let different = try rank([a], "swift", ["--model-sha256": String(repeating: "a", count: 64)])
        precondition(notMeasured.recommendation == nil && different.recommendation == nil)
        inventory.runtimes[.standard(.llamaCPP)] = nil
        let unavailable = try rank([b])
        precondition(unavailable.recommendation == nil && unavailable.excluded[0].evidence.passed == 1)
        inventory.runtimes[.standard(.llamaCPP)] = .init(version: "newer", executableSHA256: "native")
        let upgraded = try rank([b]); precondition(upgraded.recommendation == nil)
        var exact = b
        exact.executableSHA256 = "native"
        let binary = try rank([exact]); precondition(binary.recommendation?.model == "preferred")
        inventory.runtimes[.standard(.llamaCPP)] = .init(version: "measured")
        let dory = BenchmarkMetadata(family: "dory2", architecture: .looped, variant: .abliterated, quantization: "Q4_K_M",
                                     weightBytes: 3 << 30, loops: 4, layers: 52, kvHeads: 8, headDimension: 128)
        inventory.models["d"] = [.init(selection: selection("looped"), metadata: dory)]
        let one = trial("d", try dory.selectingLoops(1), tasks: [exercise("swift", result: .tokenLimit)], loops: 1)
        let two = trial("d", try dory.selectingLoops(2), tasks: [exercise("swift")], loops: 2)
        let wrongBuild = try rank([two])
        precondition(wrongBuild.recommendation == nil)
        inventory.runtimes[.dory] = .init(version: "measured")
        let loops = try rank([one, two]); precondition(loops.recommendation?.configuration.loopOverride == 2 && loops.excluded.count == 1)
        let long = trial("a", stock, tasks: [exercise("retrieval8192", target: 8192),
                                              exercise("retrieval65536", target: 65536, prompt: 8192)], track: .retrieval)
        let valid = try rank([long], "retrieval", ["--context": "8192"])
        let wrong = try rank([long], "retrieval", ["--context": "65536"]), missing = try rank([long], "retrieval")
        precondition(valid.recommendation?.configuration.context == 67_584 && wrong.recommendation == nil && missing.recommendation == nil)
        let sample = BenchmarkSuite.Sample(workload: .routing, round: 1, correct: true, firstTokenMS: 1, elapsedMS: 2,
            promptTokens: 100, generatedTokens: 10, finishReason: "stop", serverLoadMS: nil, serverPrefillMS: nil, serverDecodeMS: nil, outcome: .passed)
        let quick = trial("a", stock, tasks: [], track: .quick, samples: [sample])
        let route = try rank([quick], "routing"), tools = try rank([quick], "tools")
        precondition(route.recommendation?.model == "stock" && tools.recommendation == nil && tools.excluded.isEmpty)
        let logic = [exercise("schedule"), exercise("allocation")]
        var reasoning = trial("a", stock, tasks: logic, track: .intelligence)
        let language = trial("b", preferred, tasks: [exercise("dispatchNL"), exercise("returnsDE")], track: .intelligence)
        let byLogic = try rank([language, reasoning], "reasoning")
        let byLanguage = try rank([language, reasoning], "multilingual")
        let all = try rank([language, reasoning], "intelligence")
        precondition(byLogic.recommendation?.model == "stock" && byLanguage.recommendation?.model == "preferred" && all.recommendation == nil)
        let wrapped = QualityResult(task: "allocation", round: 1, verdict: .init(.invalidFormat, alternateCorrect: true), steps: logic[1].steps, wallMS: 1)
        let earlierFailure = trial("a", stock, tasks: [logic[0], wrapped], track: .intelligence)
        let blocked = try rank([reasoning, earlierFailure], "reasoning")
        precondition(blocked.recommendation == nil && blocked.excluded.first?.evidence.passed == 3)
        reasoning.sampledResidentBytes = 20 << 30
        let tooLarge = try rank([reasoning], "reasoning", system: cold)
        precondition(tooLarge.recommendation == nil && tooLarge.excluded.first?.shortfallBytes == 8 << 30)
        let programs = trial("b", preferred, tasks: [exercise("swift"), exercise("python")], track: .intelligence)
        let coding = try rank([programs], "coding"), mixedCode = try rank([programs, failed], "coding")
        precondition(coding.recommendation?.model == "preferred" && mixedCode.recommendation == nil)
        for args in [["coding", "--prefer", "always"], ["bad"], ["retrieval", "--context", "16384"],
                     ["agent", "--priority", "accuracy"], ["swift", "--context", "2048", "--context", "8192"]] {
            do { _ = try await BenchmarkCommand.execute(["recommend"] + args); preconditionFailure("Accepted invalid selection request") }
            catch is RuntimeError {}
        }
        try agentRanking(home: home)
        try cache(home: home)
        print("PASS: measured recommendations, repeats, task isolation, exact retrieval, runtime identity, memory and cache changes")
    }

    private static func agentRanking(home: String) throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: home).appendingPathComponent("agent-ranking")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("selected.gguf")
        let alias = root.appendingPathComponent("alias.gguf")
        try Data().write(to: source)
        try fm.createSymbolicLink(at: alias, withDestinationURL: source)
        func asset(_ source: URL, _ metadata: BenchmarkMetadata) -> BenchmarkInventory.Model {
            .init(selection: .init(source: source, label: "same display name", expectedSHA: nil, directory: false), metadata: metadata)
        }
        var inventory = BenchmarkInventory()
        inventory.models = ["b": [asset(source, preferred)], "a": [asset(root.appendingPathComponent("other.gguf"), stock)]]
        inventory.runtimes = [.standard(.llamaCPP): .init(version: "measured"), .standard(.splash): .init(version: "measured")]
        inventory.drafts["draft"] = .init(selection: .init(source: root.appendingPathComponent("draft"), label: "draft",
                                                         expectedSHA: nil, directory: true), bytes: 1 << 30)
        func ranking(_ records: [BenchmarkRecord], _ found: BenchmarkInventory? = nil,
                     system: BenchmarkResources = ample, machine: String = "Mac", os: String = "OS") throws -> AgentRanking {
            try .init(records: records, inventory: found ?? inventory, system: system, machine: machine, os: os)
        }
        let fast = trial("b", preferred, tasks: [exercise("swift", ms: 10), exercise("python", ms: 10)],
                         settings: .init(maxTokens: 256))
        let compact = trial("b", preferred, tasks: [exercise("swift", ms: 50), exercise("python", ms: 50)],
                            engine: .splash, cache: 2048)
        let step = QualityStep(elapsedMS: 100, promptTokens: 100, completionTokens: 10, cachedTokens: 0)
        let tools = QualityResult(task: "tools", round: 1, verdict: .init(.passed, total: 3),
                                  steps: [step, step, step], wallMS: 300)
        let rich = trial("b", preferred, tasks: [exercise("swift"), exercise("python"), tools,
                                               exercise("schedule"), exercise("allocation"), exercise("dispatchNL"), exercise("returnsDE")],
                         track: .intelligence, settings: .init(maxTokens: 1024))
        let unrelated = trial("a", stock, tasks: [exercise("swift", ms: 1), exercise("python", ms: 1), tools])
        let records = [unrelated, rich, compact, fast]
        let ranked = try ranking(records)
        precondition(ranked.winner(source: source, preset: .performance)?.configuration.settings?.maxTokens == 256)
        precondition(ranked.winner(source: source, preset: .memory)?.configuration.expertCacheMiB == 2048)
        precondition(ranked.winner(source: source, preset: .quality)?.configuration.settings?.maxTokens == 1024)
        precondition(ranked.winner(source: alias, preset: .quality)?.configuration.modelSHA256 == "b")
        precondition(ranked.winner(source: root.appendingPathComponent("same display name"), preset: .performance) == nil)
        precondition(ranked.winner(source: source, preset: .custom) == nil)
        precondition(ranked.winner(source: URL(string: "https://example.invalid/selected.gguf")!, preset: .performance) == nil)

        // A loaded model, swap, thermal state and pressure must not rewrite catalog policies.
        let busy = BenchmarkResources(physicalBytes: ample.physicalBytes, reclaimableEstimate: 1 << 30,
                                      swapBytes: 16 << 30, pressure: 2, thermal: 3)
        let stable = try ranking(records, system: busy)
        for preset in [AgentPreset.performance, .memory, .quality] {
            precondition(stable.winner(source: source, preset: preset)?.configuration == ranked.winner(source: source, preset: preset)?.configuration)
        }
        var impossible = fast
        impossible.sampledResidentBytes = ample.physicalBytes
        let oversized = try ranking([impossible])
        precondition(oversized.winner(source: source, preset: .performance) == nil)
        let enormous = BenchmarkMetadata(family: "qwen4exp", architecture: .hybridMoE, variant: .uncensored,
                                         quantization: "Q4_K_M", weightBytes: ample.physicalBytes, layers: 32, kvHeads: 2, headDimension: 128)
        var impossibleInventory = inventory
        impossibleInventory.models["b"] = [asset(source, enormous)]
        let estimatedImpossible = try ranking([trial("b", enormous, tasks: [exercise("swift"), exercise("python")])], impossibleInventory)
        precondition(estimatedImpossible.winner(source: source, preset: .performance) == nil)
        for identity in [("Other Mac", "OS"), ("Mac", "Other OS")] {
            let foreign = try ranking([fast], machine: identity.0, os: identity.1)
            precondition(foreign.winner(source: source, preset: .performance) == nil)
        }
        let smaller = BenchmarkResources(physicalBytes: 32 << 30, reclaimableEstimate: 32 << 30, swapBytes: 0, pressure: 1, thermal: 0)
        let differentRAM = try ranking([fast], system: smaller)
        precondition(differentRAM.winner(source: source, preset: .performance) == nil)

        let failed = trial("b", preferred, tasks: [exercise("swift", result: .wrongAnswer), exercise("python")],
                           settings: .init(maxTokens: 256))
        let partial = trial("b", preferred, tasks: [exercise("swift")])
        let quick = trial("b", preferred, tasks: [], track: .quick)
        let retrieval = trial("b", preferred, tasks: [exercise("swift"), exercise("python")], track: .retrieval)
        let isolated = trial("b", preferred, tasks: [exercise("swift"), exercise("python")], engine: .splash,
                             settings: .init(prefix: .isolated))
        for invalid in [[fast, failed], [partial], [quick], [retrieval], [isolated]] {
            let rejected = try ranking(invalid)
            precondition([AgentPreset.performance, .memory, .quality].allSatisfy { rejected.winner(source: source, preset: $0) == nil })
        }
        var changed = inventory
        changed.runtimes[.standard(.llamaCPP)] = .init(version: "different")
        let changedRuntime = try ranking([fast], changed)
        precondition(changedRuntime.winner(source: source, preset: .performance) == nil)
        changed = inventory
        changed.drafts = [:]
        let missingDraft = try ranking([compact], changed)
        precondition(missingDraft.winner(source: source, preset: .memory) == nil)
        changed = inventory
        changed.models["a"] = [asset(source, stock)]
        let conflictingIdentity = try ranking(records, changed)
        precondition(conflictingIdentity.winner(source: source, preset: .performance) == nil)

        // More observations win a quality tie before timing; a failed additional
        // check never becomes evidence merely because the coding checks passed.
        let repeated = trial("b", preferred, tasks: [exercise("swift"), exercise("python"),
                                                    exercise("swift", round: 2), exercise("python", round: 2)],
                             rounds: 2, settings: .init(maxTokens: 768))
        let reliable = try ranking([fast, repeated])
        precondition(reliable.winner(source: source, preset: .quality)?.configuration.settings?.maxTokens == 768)
        let badTools = trial("b", preferred, tasks: [exercise("swift"), exercise("python"), exercise("tools", result: .wrongAnswer)],
                             settings: .init(maxTokens: 1536))
        let lessReliable = try ranking([badTools, fast])
        precondition(lessReliable.winner(source: source, preset: .quality)?.configuration.settings?.maxTokens == 256)
    }

    private static func cache(home: String) throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: home).appendingPathComponent("recommendation-cache")
        defer { try? fm.removeItem(at: root) }
        let repo = root.appendingPathComponent("models--fixture--Draft")
        let snapshot = repo.appendingPathComponent("snapshots/revision")
        let blobs = repo.appendingPathComponent("blobs")
        try fm.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try fm.createDirectory(at: blobs, withIntermediateDirectories: false)
        for (file, content) in [("config.json", "{}"), ("model.safetensors", "weights")] {
            let blob = blobs.appendingPathComponent(file)
            try Data(content.utf8).write(to: blob)
            try fm.createSymbolicLink(at: snapshot.appendingPathComponent(file), withDestinationURL: blob)
        }
        let model = try BenchmarkModel.select(snapshot.path)
        let sha = try model.snapshot(at: root.appendingPathComponent("copy"))
        let metadata = try BenchmarkInspector.inspect(url: snapshot, displayName: model.label)
        let run = trial(sha, metadata, tasks: [], engine: .mlx, track: .quick)
        var found = BenchmarkInventory()
        try found.resolveCache([run], ollama: root.path, hub: root.path)
        precondition(found.models[sha]?.first?.label == "fixture/Draft")
        try Data("[]".utf8).write(to: blobs.appendingPathComponent("config.json"))
        var changed = BenchmarkInventory()
        try changed.resolveCache([run], ollama: root.path, hub: root.path)
        precondition(changed.models[sha] == nil)
    }
}

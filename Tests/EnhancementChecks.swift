import Foundation

enum EnhancementChecks {
    static func run(home: String) async throws {
        let dir = URL(fileURLWithPath: home).appendingPathComponent("tuning-checks")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("Qwen4.gguf")
        try Data("GGUF test".utf8).write(to: path)
        let model = try BenchmarkModel.select(path.path)
        let system = BenchmarkResources(physicalBytes: 64 << 30, reclaimableEstimate: 32 << 30,
                                        swapBytes: 0, pressure: 1, thermal: 0)
        var metadata = BenchmarkMetadata(family: "qwen4exp", architecture: .hybridMoE, variant: .uncensored,
            quantization: "Q4_K_M", weightBytes: 36 << 30, experts: 256, activeExperts: 8, layers: 41, kvHeads: 2,
            headDimension: 256, embeddingTableBytes: 12 << 30, routedExpertBytes: 19 << 30)
        func rejects(_ operation: () throws -> Void) {
            do { try operation(); preconditionFailure("Accepted an incompatible enhancement") } catch {}
        }
        let splash = ModelEnhancement(speculation: .dflash2, kv: .int8)
        let two = ModelEnhancement(loop: .two, speculation: .dflash2, kv: .int8, adapterSHA256: try LoopAdapterStore.digest(2))
        let three = ModelEnhancement(loop: .three, speculation: .dflash2, kv: .nvfp4, adapterSHA256: try LoopAdapterStore.digest(3))
        let mtp = ModelEnhancement(speculation: .mtp)
        rejects { try mtp.validate(engine: .llamaCPP, metadata: metadata, model: path, draft: nil) }
        metadata.hasNextTokenHead = true
        let command = try mtp.launchArguments(engine: .llamaCPP, metadata: metadata, model: path, draft: nil, home: dir,
            thinking: .off, launcher: .init(binary: path, version: "b13753", llamaBuild: .standard))
        precondition(command == ["--spec-type", "draft-mtp"])
        rejects { try two.validateEngine(.llamaCPP) }
        rejects { try mtp.validateEngine(.splash) }
        rejects { try three.validateEngine(.rapidMLX) }
        rejects { try ModelEnhancement(loop: .two, speculation: .mtp, adapterSHA256: two.adapterSHA256).validateEngine(.rapidMLX) }
        rejects { try ModelEnhancement(loop: .two, speculation: .dflash2, adapterSHA256: three.adapterSHA256).validateEngine(.splash) }
        rejects { _ = try ModelEnhancement.parse(["--qwen-loop": "adaptive"], engine: .splash, model: model) }
        rejects { _ = try ModelEnhancement.parse(["--qwen-loop": "4"], engine: .splash, model: model) }
        rejects { _ = try BenchmarkCommand.Plan(["llama.cpp", path.path, "--loops", "2", "--qwen-loop", "2"]) }
        rejects { _ = try BenchmarkCommand.Plan(["rapid-mlx", path.path, "--speculation", "mtp"]) }
        try Data("{}".utf8).write(to: dir.appendingPathComponent("config.json"))
        rejects { try splash.validate(engine: .splash, metadata: metadata, model: path, draft: dir) }
        try Data(#"{"hidden_size":2048,"vocab_size":248320,"dflash_config":{"target_layer_ids":[19,23,27,31,35]}}"#.utf8).write(to: dir.appendingPathComponent("config.json"))
        let flags = try splash.launchArguments(engine: .splash, metadata: metadata, model: path, draft: dir, home: dir,
                                               thinking: .xhigh, launcher: .init(binary: path, version: "1.9.3"))
        precondition(flags == ["--reasoning-effort", "xhigh", "--kv-format", "int8"])
        var sizes: [UInt64] = []
        for option in [splash, two, three] {
            let plan = try BenchmarkMemoryPlan(metadata, engine: .splash, context: 4096, system: system,
                                              draftBytes: 1 << 30, expertMiB: 3072, enhancement: option)
            let admitted = try plan.admit(.streamed)
            precondition(admitted.arguments.contains("--expert-memory") && admitted.arguments.contains("3221225472"))
            sizes.append(admitted.memory.estimatedBytes)
            rejects { _ = try plan.admit(.standard) }
        }
        precondition(sizes[0] < sizes[1] && sizes[1] < sizes[2], "Extra loop state escaped admission")
        let history = BenchmarkHistory(directory: dir)
        func record(_ options: ModelEnhancement?, thinking: BenchmarkSuite.Thinking = .high) -> BenchmarkRecord {
            let conditions = BenchmarkRecord.Conditions(suite: 2, modelSHA256: "same", draftSHA256: "draft", variant: .uncensored,
                context: 4096, rounds: 1, machine: "test", physicalBytes: system.physicalBytes, os: "test",
                settings: .init(thinking: thinking, enhancement: options))
            return BenchmarkRecord(date: Date(), conditions: conditions, engine: .splash, serverVersion: "1.9.3", metadata: metadata,
                memory: .init(estimatedBytes: 1, assumptions: []), before: system, after: system, reportedMemoryBytes: nil, readyMS: 1, samples: [])
        }
        let original = record(splash)
        var otherBuild = record(two)
        otherBuild.executableSHA256 = "changed"
        precondition(EnhancementSelection.matched(original, record(two)) && !EnhancementSelection.matched(original, otherBuild))
        precondition(!EnhancementSelection.matched(original, record(two, thinking: .low)))
        precondition(EnhancementSelection.matchedLoops(original, record(two)))
        precondition(!EnhancementSelection.matchedLoops(original, record(three)), "Mixed cache precision in a loop sweep")
        precondition(!EnhancementSelection.matchedLoops(original, record(nil)) && !EnhancementSelection.matchedLoops(original, otherBuild))
        var mismatched = two
        mismatched.adapterSHA256 = three.adapterSHA256
        precondition(!EnhancementSelection.matchedLoops(original, record(mismatched)))
        var config = EnhancementSelection()
        config.loop = .three; config.kv = .int8; config.thinking = .low; config.memory = .streamed
        config.output = 1024; config.rounds = 2; config.track = .intelligence
        let sweep = config.trials(.loops)
        precondition(sweep.map(\.loop) == [.off, .two, .three])
        for var trial in sweep {
            trial.loop = config.loop
            precondition(trial == config, "A non-loop setting changed between arms")
        }
        for mode in [nil, splash, two, three] { _ = try await history.record { record(mode) } }
        let groups = try history.comparisons()
        precondition(groups.count == 4, "Loop adapter history merged with plain or legacy runs")
        let input = Data(#"{"model":"local","messages":[{"role":"user","content":"test"}]}"#.utf8)
        let chat = try ServingChat(input)
        let profile = RuntimeProfile(id: "test", engine: .splash, endpoint: URL(string: "http://127.0.0.1:18089")!, context: 4096)
        for effort in [BenchmarkSuite.Thinking.off, .low, .high, .xhigh] {
            let request = try chat.request(profile: profile, modelID: "test", settings: .init(thinking: effort, enhancement: two))
            let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            precondition(body["reasoning_effort"] as? String == (effort == .off ? "none" : effort.rawValue))
        }
        let plan = try BenchmarkCommand.Plan(["splash", path.path, "--draft", dir.path, "--qwen-loop", "2", "--kv-format", "int8"])
        precondition(plan.settings.enhancement == two)
        let session = ServingSession(selection: try ServingSelection(workload: "general", options: [:]), idle: .seconds(1), history: history, manualPlan: plan)
        try await session.handle("POST", "/v1/session", Data(#"{"workload":"swift"}"#.utf8)) { code, _, _ in precondition(code == 400) }
        let rejected = await session.snapshot()
        precondition(rejected.error == nil && !rejected.busy, "A blocked client override showed a false engine failure")
        try await session.handle("GET", "/v1/models", Data()) { code, _, payload in
            precondition(code == 200 && !String(decoding: payload, as: UTF8.self).contains("performance"))
        }
        await session.shutdown()
        print("PASS: Qwen4 loop, speculation and draft compatibility, admission, thinking policy, session isolation and matched comparisons")
    }
}

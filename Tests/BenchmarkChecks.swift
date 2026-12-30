import CryptoKit
import Foundation

struct BenchmarkChecks {
    static func run(home: String) async throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: home).appendingPathComponent("bench-fixtures")
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let weights = Data("GGUF fixture".utf8)
        let sha = BenchmarkModel.hex(SHA256.hash(data: weights))
        let blob = root.appendingPathComponent("blobs/sha256-" + sha)
        try fm.createDirectory(at: blob.deletingLastPathComponent(), withIntermediateDirectories: true)
        try weights.write(to: blob)
        for name in ["A", "Z-Uncensored"] {
            let path = root.appendingPathComponent("manifests/hf.co/org/\(name)/Q4_K_M")
            try fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            let json = #"{"layers":[{"mediaType":"application/vnd.ollama.image.model","digest":"sha256:\#(sha)","size":\#(weights.count)}]}"#
            try Data(json.utf8).write(to: path)
        }
        let tags = BenchmarkModel.candidates(root: root.path)
        precondition(tags.map(\.tag) == ["hf.co/org/Z-Uncensored:Q4_K_M", "hf.co/org/A:Q4_K_M"])
        let selected = try BenchmarkModel.select(tags[0].tag, root: root.path)
        let snapshot = root.appendingPathComponent("model.gguf")
        let actual = try selected.snapshot(at: snapshot)
        precondition(sha == actual)
        let large = root.appendingPathComponent("boundary.gguf")
        let payload = Data(repeating: 0x5a, count: (4 << 20) + 17)
        try payload.write(to: large)
        let boundary = try BenchmarkModel.select(large.path)
        let verified = try boundary.snapshot(at: root.appendingPathComponent("copy.gguf"))
        precondition(verified == BenchmarkModel.hex(SHA256.hash(data: payload)))
        try rejected {
            _ = try boundary.snapshot(at: root.appendingPathComponent("interrupted.gguf")) {
                throw RuntimeError("Stop under pressure during hashing.")
            }
        }
        try Data(repeating: 0, count: weights.count).write(to: blob)
        let cloned = try Data(contentsOf: snapshot)
        let link = root.appendingPathComponent("Heretic.gguf")
        try fm.createSymbolicLink(at: link, withDestinationURL: snapshot)
        let linked = try BenchmarkModel.select(link.path)
        precondition(linked.source.path == snapshot.resolvingSymlinksInPath().path && BenchmarkInspector.variant(linked.label) == .heretic)
        let hub = root.appendingPathComponent("models--org--Test")
        let revision = hub.appendingPathComponent("snapshots/main")
        try fm.createDirectory(at: revision, withIntermediateDirectories: true)
        try fm.createDirectory(at: hub.appendingPathComponent("blobs"), withIntermediateDirectories: false)
        let damaged = hub.appendingPathComponent("blobs/" + sha)
        try Data("wrong".utf8).write(to: damaged)
        let alias = revision.appendingPathComponent("Test.gguf")
        try fm.createSymbolicLink(at: alias, withDestinationURL: damaged)
        let hf = try BenchmarkModel.select(alias.path)
        try rejected { _ = try hf.snapshot(at: root.appendingPathComponent("bad-hf.gguf")) }
        precondition(cloned == weights)
        try rejected { _ = try selected.snapshot(at: root.appendingPathComponent("corrupt.gguf")) }
        try rejected { _ = try BenchmarkModel.select("hf.co/../A:Q4_K_M", root: root.path) }
        let directory = root.appendingPathComponent("draft")
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        try Data("{}".utf8).write(to: directory.appendingPathComponent("config.json"))
        try rejected { _ = try BenchmarkCommand.draftSize(directory) }
        try fm.createSymbolicLink(at: directory.appendingPathComponent("draft.safetensors"), withDestinationURL: snapshot)
        let draftSize = try BenchmarkCommand.draftSize(directory)
        precondition(draftSize == UInt64(weights.count))
        for args in [["openai", snapshot.path], ["splash", snapshot.path], ["mlx", snapshot.path],
                     ["ollama", snapshot.path, "--suite", "quality"],
                     ["llama.cpp", snapshot.path, "--loops", "0"], ["ollama", snapshot.path, "--loops", "2"],
                     ["splash", snapshot.path, "--draft", directory.path, "--suite", "retrieval", "--context", "65536"],
                     ["splash", snapshot.path, "--draft", directory.path, "--suite", "quality", "--prefix", "isolated"],
                     ["ollama", snapshot.path, "--memory", "mapped"], ["llama.cpp", snapshot.path, "--memory", "streamed"],
                     ["splash", snapshot.path, "--draft", directory.path, "--expert-cache-mib", "2048"],
                     ["splash", snapshot.path, "--draft", directory.path, "--memory", "streamed", "--expert-cache-mib", "0"],
                     ["mlx", directory.path, "--memory", "mapped"], ["ollama", snapshot.path, "--memory", "force"],
                     ["ollama", snapshot.path, "--rounds", "11"], ["llama.cpp", snapshot.path, "--context", "-1"],
                     ["ollama", snapshot.path, "--port", "11434"], ["ollama", snapshot.path, "--rounds", "1", "--rounds", "2"]] {
            try rejected { _ = try BenchmarkCommand.Plan(args) }
        }
        let longPlan = try BenchmarkCommand.Plan(["splash", snapshot.path, "--draft", directory.path, "--suite", "retrieval", "--max-tokens", "2048"])
        precondition(longPlan.context >= 65_536 + longPlan.settings.maxTokens && longPlan.track.version != BenchmarkSuite.version)
        let cpp = try BenchmarkCommand.Plan(["llama.cpp", snapshot.path, "--suite", "quality", "--loops", "2"])
        precondition(cpp.loops == 2 && cpp.draft == nil && cpp.track == .quality)
        let resources = BenchmarkResources(physicalBytes: 64 << 30, reclaimableEstimate: 50 << 30, swapBytes: 1 << 30, pressure: 1, thermal: 0)
        try rejected { try resources.check(estimate: 48 << 30) }
        try rejected { try resources.check(baseline: 0) }
        let warning = BenchmarkResources(physicalBytes: 64 << 30, reclaimableEstimate: 55 << 30, swapBytes: 0, pressure: 2, thermal: 0)
        try rejected { try warning.check(estimate: 1) }
        let invoice = #"{"aantal":3,"totaal_cent":4182,"id":"AB-708"}"#
        func reply(_ text: String, finish: String = "stop", ms: Double = 50) -> BenchmarkReply {
            BenchmarkReply(text: text, promptTokens: 30, generatedTokens: 5, firstTokenMS: 10, elapsedMS: ms, finishReason: finish)
        }
        let task = BenchmarkSuite.Workload.invoiceNL
        precondition(task.score(reply(invoice)) == .passed)
        precondition(task.score(reply(invoice, finish: "length")) == .tokenLimit)
        precondition(task.score(reply(invoice.replacingOccurrences(of: "4182", with: "\"4182\""))) == .invalidFormat)
        precondition(task.score(reply("```json\n" + invoice + "\n```")) == .invalidFormat)
        precondition(task.fencedPayload(reply("```json\n" + invoice + "\n```"), thinking: .off) == true)
        precondition(task.fencedPayload(reply("```json\n" + invoice + "\n```"), thinking: .low) == nil)
        precondition(task.score(reply(invoice.replacingOccurrences(of: "{", with: "{\"extra\":0,"))) == .invalidFormat)
        precondition(task.score(reply(invoice.replacingOccurrences(of: "4182", with: "3972"))) == .wrongAnswer)
        precondition(task.score(reply("work</think>" + invoice), thinking: .low) == .passed)
        precondition(task.score(reply(invoice), thinking: .high) == .missingFinalAnswer)
        precondition(task.score(reply(invoice + "</think>wrong"), thinking: .high) == .invalidFormat)
        precondition(task.score(reply("work</think>" + invoice, finish: "length"), thinking: .high) == .tokenLimit)
        let system = "<|im_start|>system\nReasoning effort is set to off.<|im_end|>\n"
        precondition(task.prompt(family: "qwen4exp") == system + "<|im_start|>user\n\(task.instruction)<|im_end|>\n<|im_start|>assistant\n<think></think>")
        precondition(task.prompt(family: "qwen4exp", thinking: .low).hasSuffix("assistant\n<think>"))
        try rejected { try BenchmarkSuite.Settings(maxTokens: 2048).validate(engine: .splash, family: "qwen4exp", context: 2048, track: .quick) }
        try rejected { try BenchmarkSuite.Settings(thinking: .low).validate(engine: .splash, family: "llama", context: 4096, track: .quick) }
        try rejected { try BenchmarkSuite.Settings(prefix: .isolated).validate(engine: .ollama, family: "qwen4exp", context: 4096, track: .quick) }
        try rejected { try BenchmarkSuite.Settings().validate(engine: .llamaCPP, family: "muse-glimmer", context: 4096, track: .quality) }
        try rejected { try BenchmarkSuite.Settings(thinking: .low).validate(engine: .llamaCPP, family: "muse-glimmer", context: 4096, track: .quick) }
        let good = [invoice, invoice, "50", "[4,11,3,12,8,1,2,4]", "DS,AP", "[1854,1271,1353]"]
        var prompts: [String] = []
        let samples = try await BenchmarkSuite.measure(engine: .llamaCPP, port: 8080, model: "a", family: "qwen4exp", context: 2048, rounds: 1) { request in
            let index = prompts.count
            prompts.append(request.prompt)
            return reply(good[index], ms: index == 0 ? 2000 : Double(index * 10))
        }
        precondition(prompts[0] == prompts[1] && Set(prompts).count == 5)
        precondition(samples.allSatisfy(\.correct))
        precondition(samples[1].matchesColdText == true && samples[2].matchesColdText == nil)
        var salts = Set<String>()
        let different = try await BenchmarkSuite.measure(engine: .splash, port: 8080, model: "a", family: "qwen4exp", context: 4096,
            rounds: 1, settings: .init(maxTokens: 2048, prefix: .isolated)) { request in
            guard request.maxTokens == 2048, let salt = request.cacheSalt, salts.insert(salt).inserted else {
                throw RuntimeError("Invalid isolated generation settings")
            }
            return reply(salts.count == 1 ? invoice : "wrong")
        }
        precondition(different[1].matchesColdText == false && different[1].outcome == .invalidFormat)
        let operation = Task {
            try await BenchmarkSuite.measure(engine: .ollama, port: 8080, model: "b", family: "qwen4exp", context: 2048, rounds: 1) { _ in
                try await Task.sleep(for: .seconds(5))
                throw RuntimeError("Cancellation was ignored.")
            }
        }
        operation.cancel()
        do { _ = try await operation.value; preconditionFailure("Cancelled suite completed.") } catch is CancellationError {}

        let metadata = BenchmarkMetadata(family: "qwen4exp", architecture: .hybridMoE, variant: .uncensored, quantization: "Q4_K_M", weightBytes: 10)
        func result(_ sha: String, _ engine: RuntimeID, _ variant: BenchmarkVariant = .uncensored, draft: String? = nil,
                    mode: BenchmarkMemoryMode? = nil, expertMiB: Int? = nil, settings: BenchmarkSuite.Settings? = nil,
                    loops: Int? = nil) -> BenchmarkRecord {
            var match = BenchmarkRecord.Conditions(suite: 1, modelSHA256: sha, draftSHA256: draft, variant: variant, context: 2048, rounds: 1,
                                                   machine: "fixture", physicalBytes: resources.physicalBytes, os: "fixture")
            match.memoryMode = mode
            match.expertCacheMiB = expertMiB
            match.settings = settings
            match.loopOverride = loops
            return BenchmarkRecord(date: Date(), conditions: match, engine: engine, serverVersion: nil, metadata: metadata,
                                   memory: BenchmarkMemory(estimatedBytes: 20, assumptions: []), before: resources, after: resources,
                                   reportedMemoryBytes: nil, readyMS: 30, samples: samples)
        }
        let history = BenchmarkHistory(directory: root)
        let first = try await history.record { result(sha, .ollama) }
        precondition(first.summary.coldAnswerMS == 2030 && first.summary.coldFirstTextMS == 40)
        precondition(first.summary.medianAnswerMS == 30 && first.summary.attempted == 5 && first.summary.serverDecodeTokensPerSecond == nil)
        _ = try await history.record { result(sha, .llamaCPP) }
        _ = try await history.record { result("other", .llamaCPP) }
        _ = try await history.record { result(sha, .llamaCPP, .unspecified) }
        _ = try await history.record { result(sha, .splash, draft: "different") }
        _ = try await history.record { result(sha, .llamaCPP, mode: .mapped) }
        _ = try await history.record { result(sha, .splash, draft: "same", mode: .streamed, expertMiB: 2048) }
        _ = try await history.record { result(sha, .splash, draft: "same", mode: .streamed, expertMiB: 4096) }
        _ = try await history.record { result(sha, .splash, settings: .init(maxTokens: 512)) }
        _ = try await history.record { result(sha, .splash, settings: .init(maxTokens: 1024)) }
        _ = try await history.record { result(sha, .splash, settings: .init(maxTokens: 512, thinking: .low)) }
        _ = try await history.record { result(sha, .splash, settings: .init(maxTokens: 512, prefix: .isolated)) }
        _ = try await history.record { result(sha, .llamaCPP, settings: .init(maxTokens: 512), loops: 2) }
        _ = try await history.record { result(sha, .llamaCPP, settings: .init(maxTokens: 512), loops: 4) }
        let groups = try history.comparisons()
        precondition(groups.filter { $0.conditions.settings == nil }.map { $0.runs.count }.sorted() == [1, 1, 1, 1, 1, 1, 2])
        precondition(groups.filter { $0.conditions.settings != nil }.count == 6)
        let graded = BenchmarkRecord(date: Date(), conditions: first.conditions, engine: .splash, serverVersion: nil,
            metadata: metadata, memory: first.memory, before: resources, after: resources, reportedMemoryBytes: nil,
            readyMS: 100, samples: [], quality: [
                QualityResult(task: "test", round: 1, verdict: .init(.passed), steps: [], wallMS: 10),
                QualityResult(task: "test", round: 2, verdict: .init(.tokenLimit), steps: [], wallMS: 30)])
        let restored = try JSONDecoder().decode(QualityResult.self, from: BenchmarkHistory.encode(graded.quality![1]))
        precondition(restored.verdict.outcome == .tokenLimit && graded.summary.attempted == 2 && graded.summary.correct == 1)
        precondition(graded.summary.limited == 1 && graded.summary.byTask["test"]?.medianMS == 20 && graded.summary.medianFirstTextMS == nil)
        precondition(groups.first(where: { $0.conditions.memoryMode == .mapped })?.runs.count == 1)
        let saved = try BenchmarkHistory.encode(history.read())
        let privateText = String(decoding: saved, as: UTF8.self)
        precondition(!privateText.contains("AB-708") && !privateText.contains("DS,AP") && !privateText.contains(home))
        do {
            _ = try await history.record { throw CancellationError() }
            preconditionFailure("Stored an interrupted run.")
        } catch is CancellationError {}
        let unchanged = try BenchmarkHistory.encode(history.read())
        precondition(unchanged == saved)
        let file = root.appendingPathComponent("benchmarks-v1.json")
        try Data("broken".utf8).write(to: file)
        do {
            _ = try await history.record { preconditionFailure("Launched with corrupt history.") }
            preconditionFailure("Replaced corrupt history.")
        } catch is DecodingError {}
        let preserved = try String(contentsOf: file, encoding: .utf8)
        precondition(preserved == "broken")

        // No vendor executable. Exercise process-group isolation and reap even in a cancelled task.
        let child = try BenchmarkChild(binary: URL(fileURLWithPath: "/bin/sleep"), arguments: ["10"], environment: ["HOME": root.path], home: root)
        precondition(child.running)
        let cleanup = Task { await child.stop() }
        cleanup.cancel()
        await cleanup.value
        precondition(!child.running)
    }

    private static func rejected(_ operation: () throws -> Void) throws {
        do { try operation() } catch is RuntimeError { return }
        throw RuntimeError("An invalid benchmark input was accepted.")
    }
}

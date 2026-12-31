import Foundation

/// Synthetic, isolated files only; never opens installed models or starts a runtime.
enum BenchmarkInspectorChecks {
    static func run(home: String) throws {
        let root = URL(fileURLWithPath: home).appendingPathComponent("inspector-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var serial = 0
        func file(_ data: Data) throws -> URL {
            serial += 1
            let url = root.appendingPathComponent("blob-\(serial)") // Extensionless Ollama blobs are valid input.
            try data.write(to: url)
            return url
        }
        func inspect(_ entries: [Entry], name: String = "misleading-900B-A1B", version: UInt64 = 3) throws -> BenchmarkMetadata {
            try BenchmarkInspector.inspect(url: file(gguf(entries, version: version)), displayName: name)
        }
        func snapshot(_ config: [String: Any], name: String = "Qwen4-900B-A1B") throws -> BenchmarkMetadata {
            serial += 1
            let url = root.appendingPathComponent("snapshot-\(serial)")
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: config).write(to: url.appendingPathComponent("config.json"))
            try Data(repeating: 0, count: 4_096).write(to: url.appendingPathComponent("model.safetensors"))
            return try BenchmarkInspector.inspect(url: url, displayName: name)
        }
        let base: [Entry] = [text("general.architecture", "qwen4exp"), number("qwen4exp.context_length", 131_072, type: 10, width: 8),
                             number("qwen4exp.block_count", 40, type: 5), number("qwen4exp.expert_count", 256),
                             number("qwen4exp.expert_used_count", 8, type: 0, width: 1), number("qwen4exp.attention.head_count_kv", 4, type: 2, width: 2),
                             number("qwen4exp.attention.head_count", 32), number("qwen4exp.embedding_length", 4_096), number("general.file_type", 15)]
        let qwen = try inspect(base, name: "Qwen4-35B:Q8_0")
        precondition(qwen.family == "qwen4exp" && qwen.architecture == .hybridMoE)
        precondition(qwen.experts == 256 && qwen.activeExperts == 8 && qwen.layers == 40)
        precondition(qwen.contextLimit == 131_072 && qwen.kvHeads == 4 && qwen.headDimension == 128)
        precondition(qwen.quantization == "Q4_K_M" && qwen.variant == .unspecified)
        precondition(qwen.weightBytes == UInt64(gguf(base).count))
        precondition(qwen.routedExpertBytes == nil && qwen.embeddingTableBytes == nil)
        // Tensor names, encodings and shapes, not gaps between offsets or the model label.
        var layout = GGUFResidency(tensors: 3)
        layout.record(name: "per_layer_token_embd.weight", shape: [128, 4], type: 20, offset: 0)
        layout.record(name: "blk.0.ffn_down_exps.weight", shape: [256, 1, 256], type: 12, offset: 320)
        layout.record(name: "blk.0.ffn_gate_shexp.weight", shape: [256, 2], type: 12, offset: 37_184)
        layout.finish(dataBytes: 37_472, alignment: 32)
        var sized = qwen
        layout.apply(to: &sized)
        precondition(sized.embeddingTableBytes == 288 && sized.routedExpertBytes == 36_864)
        // Q4_K_M container with a Q5_0 embedding table (four 22-byte blocks per row).
        var mixed = Data("GGUF".utf8) + uint(3, width: 4) + uint(1, width: 8) + uint(UInt64(base.count), width: 8)
        for entry in base { mixed += string(entry.key) + uint(entry.type, width: 4) + entry.payload }
        mixed += string("per_layer_token_embd.weight") + uint(2, width: 4) + uint(128, width: 8)
        mixed += uint(8, width: 8) + uint(6, width: 4) + uint(0, width: 8)
        while mixed.count % 32 != 0 { mixed.append(0) }
        mixed += Data(repeating: 0, count: 704)
        let atomic = try BenchmarkInspector.inspect(url: file(mixed), displayName: "mixed")
        precondition(atomic.quantization == "Q4_K_M" && atomic.embeddingTableBytes == 704)
        var overlap = GGUFResidency(tensors: 2)
        overlap.record(name: "per_layer_token_embd.weight", shape: [128, 4], type: 20, offset: 0)
        overlap.record(name: "weight", shape: [128], type: 1, offset: 64)
        overlap.finish(dataBytes: 512, alignment: 32)
        var ambiguous = qwen
        overlap.apply(to: &ambiguous)
        precondition(ambiguous.embeddingTableBytes == nil)
        let fallback = try inspect([text("general.architecture", "qwen4exp"), number("general.file_type", 999)], name: "Qwen4-35B:Q4_K_M")
        precondition(fallback.quantization == "Q4_K_M" && fallback.architecture == .hybridMoE)
        let v2 = try inspect([text("general.architecture", "muse_glimmer")], version: 2)
        precondition(v2.family == "muse_glimmer" && v2.architecture == .dense)
        let muse = try inspect([text("general.architecture", "muse-glimmer")])
        let cascade = try inspect([text("general.architecture", "nemotron_h_moe")])
        precondition(muse.architecture == .dense && cascade.architecture == .hybridMoE)
        try rejects { _ = try cascade.selectingLoops(2) }
        let perLayer = try inspect([text("general.architecture", "llama"),
                                   Entry("llama.attention.head_count_kv", 9, uint(4, width: 4) + uint(2, width: 8) + uint(0, width: 4) + uint(8, width: 4))])
        precondition(perLayer.kvHeads == nil && perLayer.architecture == .dense)
        let nemotron = [text("general.architecture", "nemotron_h_moe"), number("nemotron_h_moe.block_count", 4),
                        number("nemotron_h_moe.attention.head_count", 32), number("nemotron_h_moe.attention.key_length", 128)]
        func headMap(_ values: [UInt64]) -> Entry {
            var data = uint(5, width: 4) + uint(UInt64(values.count), width: 8)
            for value in values { data += uint(value, width: 4) }
            return Entry("nemotron_h_moe.attention.head_count_kv", 9, data)
        }
        let sparse = try inspect(nemotron + [headMap([0, 2, 0, 2])])
        let sparseMemory = try BenchmarkInspector.memory(sparse, engine: .llamaCPP, context: 67_584)
        precondition(sparse.attentionLayers == 2 && sparse.kvHeads == 2 && sparseMemory.kvBytes == 67_584 * 2 * 2 * 128 * 4)
        try rejects { _ = try inspect(nemotron + [headMap([0, 2])]) }
        try rejects { _ = try inspect(nemotron + [headMap([0, 0, 0, 0])]) }
        try rejects { _ = try inspect(nemotron + [headMap([0, 2, 0, 0xffff_ffff])]) }
        let recurrent = [text("general.architecture", "qwen35"), number("qwen35.block_count", 65),
                         number("qwen35.attention.head_count_kv", 4), number("qwen35.attention.head_count", 24),
                         number("qwen35.attention.key_length", 256), number("qwen35.ssm.state_size", 128)]
        let hybridKV = try inspect(recurrent + [number("qwen35.full_attention_interval", 4), number("qwen35.nextn_predict_layers", 1)])
        let hybridMemory = try BenchmarkInspector.memory(hybridKV, engine: .llamaCPP, context: 24_576)
        precondition(hybridMemory.kvBytes == 24_576 * 17 * 4 * 256 * 4)
        let unknownInterval = try inspect(recurrent)
        precondition(unknownInterval.attentionLayers == nil)
        try rejects { _ = try inspect(recurrent + [number("qwen35.full_attention_interval", 4), number("qwen35.nextn_predict_layers", 65)]) }
        let dory = try inspect([text("general.architecture", "dory2"), number("dory2.num_loops", 4), number("dory2.block_count", 5),
                                text("dory2.layer_pattern", "*M*-*"), number("dory2.input_layer_count", 1),
                                number("dory2.recurrent_layer_count", 3), number("dory2.output_layer_count", 1)])
        let doryMemory = try BenchmarkInspector.memory(dory, engine: .llamaCPP, context: 8192)
        precondition(dory.attentionLayers == 3 && dory.repeatedAttentionLayers == 1 && doryMemory.kvBytes == 8192 * 6 * 8 * 128 * 4)

        // Large tokenizer metadata is skipped, including a scalar template larger than the retained-string limit.
        var tokens = uint(8, width: 4) + uint(100_000, width: 8)
        let token = string("x")
        for _ in 0..<100_000 { tokens.append(token) }
        let floats = uint(6, width: 4) + uint(1_000_000, width: 8) + Data(repeating: 0, count: 4_000_000)
        let large = try inspect([text("general.architecture", "qwen3_8"), Entry("tokenizer.ggml.tokens", 9, tokens),
                                 Entry("tokenizer.ggml.scores", 9, floats), text("tokenizer.chat_template", String(repeating: "a", count: 70_000)),
                                 number("qwen3_8.block_count", 28), number("qwen3_8.attention.head_count_kv", 8)])
        precondition(large.architecture == .dense && large.layers == 28 && large.kvHeads == 8)
        let mechanism = try inspect([text("general.architecture", "custom_hybrid"), number("custom_hybrid.expert_count", 16),
                                     Entry("custom_hybrid.layer_types", 9, uint(8, width: 4) + uint(2, width: 8) + string("mamba") + string("attention"))])
        precondition(mechanism.architecture == .hybridMoE && mechanism.experts == 16)

        let dense = try snapshot(["model_type": "vision_wrapper", "num_hidden_layers": 900,
                                  "quantization": ["bits": 4, "group_size": 64],
                                  "text_config": ["model_type": "qwen3_8", "num_hidden_layers": 28,
                                                  "num_attention_heads": 24, "num_key_value_heads": 8,
                                                  "hidden_size": 3_072, "max_position_embeddings": 32_768]], name: "Qwen4-MoE-900B-uncensored")
        precondition(dense.family == "qwen3_8" && dense.architecture == .dense && dense.layers == 28)
        precondition(dense.quantization == "4-bit" && dense.headDimension == 128 && dense.weightBytes == 4_096)
        precondition(dense.variant == .uncensored && dense.contextLimit == 32_768)
        let nested = try snapshot(["text_config": ["language_config": ["model_type": "nemotron_h", "num_hidden_layers": 32,
                                                                      "n_routed_experts": 128, "num_experts_per_tok": 6]]])
        precondition(nested.family == "nemotron_h" && nested.architecture == .hybridMoE && nested.activeExperts == 6)
        let hybrid = try snapshot(["model_type": "nemotron_h"], name: "unlabeled")
        precondition(hybrid.architecture == .hybrid && hybrid.experts == nil)
        for name in ["Cascade-30B-A3B", "edama-Nemotron-30B"] {
            let known = try snapshot(["model_type": "nemotron_h"], name: name)
            precondition(known.architecture == .hybridMoE && known.experts == nil)
        }
        let explicitDense = try snapshot(["model_type": "nemotron_h", "num_experts": 0], name: "Cascade-30B")
        precondition(explicitDense.architecture == .hybrid)
        let looped = try snapshot(["model_type": "dory2", "num_loops": 4])
        precondition(looped.architecture == .looped && looped.loops == 4)
        let two = try looped.selectingLoops(2)
        let twoBytes = try BenchmarkInspector.memory(two, engine: .llamaCPP, context: 4096)
        let fourBytes = try BenchmarkInspector.memory(looped, engine: .llamaCPP, context: 4096)
        precondition(two.loops == 2 && twoBytes.estimatedBytes < fourBytes.estimatedBytes)
        try rejects { _ = try looped.selectingLoops(5) }
        let unknown = try snapshot(["model_type": "unrecognized"], name: "Qwen4-MoE-Cascade-30B")
        precondition(unknown.family == "unrecognized" && unknown.architecture == .unknown)
        let customLoop = try snapshot(["model_type": "llama", "num_recurrent_steps": 3])
        precondition(customLoop.architecture == .looped && customLoop.loops == 3)
        for (name, expected) in [("Maker/X-Heretic-Q8", BenchmarkVariant.heretic), ("x-APOSTATE", .apostate),
                                 ("x.Abliterated", .abliterated), ("x-uncensored", .uncensored),
                                 ("x-fine-tuned", .modified), ("Uncensoredish-Herethical-Q4", .unspecified),
                                 ("instruction-chat-roleplay", .unspecified)] {
            precondition(BenchmarkInspector.variant(name) == expected)
        }

        // Reject malformed types, duplicate keys, counts, lengths and truncated payloads without allocating them.
        try rejects { _ = try inspect([text("general.architecture", "llama"), text("llama.block_count", "40")]) }
        try rejects { _ = try inspect([text("general.architecture", "llama"), number("llama.block_count", UInt64.max, type: 11, width: 8)]) }
        try rejects { _ = try inspect([text("general.architecture", "llama"), number("llama.block_count", 1, type: 7, width: 1)]) }
        try rejects { _ = try inspect([text("general.architecture", "llama"), number("llama.block_count", 0)]) }
        try rejects { _ = try inspect([text("general.architecture", "llama"), text("general.architecture", "llama")]) }
        try rejects { _ = try inspect([text("general.architecture", "llama")], version: 1) }
        try rejects { _ = try inspect([text("general.architecture", "llama"), number("split.count", 2, type: 2, width: 2)]) }
        try rejects { _ = try inspect([text("general.architecture", "llama"), Entry("tokenizer.ggml.tokens", 9, uint(8, width: 4) + uint(UInt64.max, width: 8))]) }
        try rejects { _ = try inspect([text("general.architecture", "llama"), Entry("broken", 9, uint(4, width: 4) + uint(1_000_000, width: 8))]) }
        try rejects { _ = try inspect([text("general.architecture", "llama"), Entry("broken", 99, Data())]) }
        try rejects { _ = try inspect([text("general.architecture", "llama"), Entry("broken", 8, uint(UInt64.max, width: 8))]) }
        try rejects { _ = try snapshot(["model_type": "mixtral", "num_experts": 2, "num_experts_per_tok": 3]) }
        try rejects { _ = try snapshot(["model_type": "llama", "num_hidden_layers": 2.5]) }
        try rejects { _ = try snapshot(["model_type": "llama", "hidden_size": 129, "num_attention_heads": 8]) }
        let badJSON = root.appendingPathComponent("bad-json")
        try FileManager.default.createDirectory(at: badJSON, withIntermediateDirectories: true)
        try Data("[not-json".utf8).write(to: badJSON.appendingPathComponent("config.json"))
        try rejects { _ = try BenchmarkInspector.inspect(url: badJSON, displayName: "llama") }
        let empty = root.appendingPathComponent("empty-snapshot")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        try Data("{\"model_type\":\"llama\"}".utf8).write(to: empty.appendingPathComponent("config.json"))
        try rejects { _ = try BenchmarkInspector.inspect(url: empty, displayName: "llama") }

        // Indexes count selected shards once and reject references escaping the snapshot.
        let indexed = root.appendingPathComponent("indexed")
        try FileManager.default.createDirectory(at: indexed, withIntermediateDirectories: true)
        try Data("{\"model_type\":\"llama\"}".utf8).write(to: indexed.appendingPathComponent("config.json"))
        try Data(repeating: 0, count: 256).write(to: indexed.appendingPathComponent("part.safetensors"))
        try Data(repeating: 0, count: 512).write(to: indexed.appendingPathComponent("unreferenced.safetensors"))
        let indexURL = indexed.appendingPathComponent("model.safetensors.index.json")
        try JSONSerialization.data(withJSONObject: ["weight_map": ["a": "part.safetensors", "b": "part.safetensors"]]).write(to: indexURL)
        let selected = try BenchmarkInspector.inspect(url: indexed, displayName: "test")
        precondition(selected.weightBytes == 256)
        try JSONSerialization.data(withJSONObject: ["weight_map": ["a": "../part.safetensors"]]).write(to: indexURL)
        try rejects { _ = try BenchmarkInspector.inspect(url: indexed, displayName: "test") }
        let linked = root.appendingPathComponent("linked-snapshot")
        try FileManager.default.createDirectory(at: linked, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linked.appendingPathComponent("config.json"), withDestinationURL: indexed.appendingPathComponent("config.json"))
        try FileManager.default.createSymbolicLink(at: linked.appendingPathComponent("model.safetensors"), withDestinationURL: indexed.appendingPathComponent("part.safetensors"))
        let linkedMetadata = try BenchmarkInspector.inspect(url: linked, displayName: "linked")
        precondition(linkedMetadata.weightBytes == 256 && linkedMetadata.architecture == .dense)

        let low = try BenchmarkInspector.memory(dense, engine: .mlx, context: 1_024)
        let high = try BenchmarkInspector.memory(dense, engine: .mlx, context: 2_048)
        precondition(high.estimatedBytes - low.estimatedBytes == 4 * 28 * 8 * 128 * 1_024)
        precondition(low.estimatedBytes > dense.weightBytes)
        let repeated = BenchmarkMetadata(family: dense.family, architecture: .looped, variant: dense.variant,
                                         quantization: dense.quantization, weightBytes: dense.weightBytes,
                                         contextLimit: dense.contextLimit, loops: 3, layers: dense.layers,
                                         kvHeads: dense.kvHeads, headDimension: dense.headDimension)
        let repeatedMemory = try BenchmarkInspector.memory(repeated, engine: .mlx, context: 1_024)
        precondition(repeatedMemory.estimatedBytes - low.estimatedBytes == 2 * 4 * 28 * 8 * 128 * 1_024)
        var otherExperts = qwen
        otherExperts.activeExperts = 1
        otherExperts.experts = 512
        let full = try BenchmarkInspector.memory(qwen, engine: .ollama, context: 1_024)
        let inactive = try BenchmarkInspector.memory(otherExperts, engine: .ollama, context: 1_024)
        precondition(full.estimatedBytes == inactive.estimatedBytes && full.estimatedBytes > qwen.weightBytes)
        let heavier = BenchmarkMetadata(family: dense.family, architecture: .dense, variant: .unspecified,
                                        quantization: dense.quantization, weightBytes: dense.weightBytes * 2,
                                        contextLimit: dense.contextLimit, layers: dense.layers, kvHeads: dense.kvHeads, headDimension: dense.headDimension)
        let heavyMemory = try BenchmarkInspector.memory(heavier, engine: .mlx, context: 1_024)
        precondition(heavyMemory.estimatedBytes > low.estimatedBytes)
        try rejects { _ = try BenchmarkInspector.memory(dense, engine: .mlx, context: 0) }
        try rejects { _ = try BenchmarkInspector.memory(dense, engine: .mlx, context: 32_769) }
        let enormous = BenchmarkMetadata(family: "test", architecture: .dense, variant: .unspecified, quantization: "unknown", weightBytes: UInt64.max)
        try rejects { _ = try BenchmarkInspector.memory(enormous, engine: .ollama, context: 1) }
        var overflow = dense
        overflow.layers = Int.max
        try rejects { _ = try BenchmarkInspector.memory(overflow, engine: .mlx, context: 1_024) }
        print("PASS: GGUF/MLX metadata, bounded arrays, architecture identity, explicit variants and conservative memory scaling")
    }

    private struct Entry {
        let key: String
        let type: UInt64
        let payload: Data
        init(_ key: String, _ type: UInt64, _ payload: Data) { self.key = key; self.type = type; self.payload = payload }
    }

    private static func uint(_ value: UInt64, width: Int) -> Data {
        var little = value.littleEndian
        return withUnsafeBytes(of: &little) { Data($0.prefix(width)) }
    }

    private static func string(_ value: String) -> Data {
        let bytes = Data(value.utf8)
        return uint(UInt64(bytes.count), width: 8) + bytes
    }

    private static func text(_ key: String, _ value: String) -> Entry { Entry(key, 8, string(value)) }
    private static func number(_ key: String, _ value: UInt64, type: UInt64 = 4, width: Int = 4) -> Entry {
        Entry(key, type, uint(value, width: width))
    }

    private static func gguf(_ entries: [Entry], version: UInt64 = 3) -> Data {
        var data = Data("GGUF".utf8) + uint(version, width: 4) + uint(1, width: 8) + uint(UInt64(entries.count), width: 8)
        for entry in entries { data += string(entry.key) + uint(entry.type, width: 4) + entry.payload }
        data += string("weight") + uint(1, width: 4) + uint(128, width: 8) + uint(0, width: 4) + uint(0, width: 8)
        while data.count % 32 != 0 { data.append(0) }
        data += Data(repeating: 0, count: 512)
        return data
    }

    private static func rejects(_ action: () throws -> Void) throws {
        do { try action() } catch { return }
        throw RuntimeError("Inspector accepted invalid model metadata or memory geometry.")
    }
}

import Foundation
import CoreFoundation

/// Reads headers/configuration only. Labels describe variants, never model size or quality.
enum BenchmarkInspector {
    private enum OmittedArray { case value }

    static func inspect(url: URL, displayName: String) throws -> BenchmarkMetadata {
        try Task.checkCancellation()
        let url = url.resolvingSymlinksInPath()
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey])
        if values.isDirectory == true { return try snapshot(url, displayName: displayName) }
        guard values.isRegularFile == true, let size = values.fileSize, size >= 24 else {
            throw RuntimeError("Select a GGUF regular file or an MLX snapshot directory.")
        }
        let reader = try HeaderReader(url: url, size: UInt64(size))
        defer { try? reader.file.close() }
        guard try reader.bytes(4) == Data("GGUF".utf8) else { throw RuntimeError("The model file is not GGUF.") }
        let version = try reader.uint(4)
        guard version == 2 || version == 3 else { throw RuntimeError("Only GGUF versions 2 and 3 are supported.") }
        let tensors = try reader.uint(8), count = try reader.uint(8)
        guard tensors <= 1_000_000, count <= 65_536 else { throw RuntimeError("GGUF header counts exceed inspection limits.") }
        var facts: [String: Any] = [:]
        for index in 0..<count {
            if index % 256 == 0 { try Task.checkCancellation() }
            try reader.prefetch(minimumBytes: (count - index) * 13)
            let key = try reader.string(maximum: 1_024)
            guard facts[key] == nil else { throw RuntimeError("GGUF contains a duplicate metadata key.") }
            let type = try reader.uint(4)
            let keepArray = key.hasSuffix("layer_types") || key.hasSuffix("block_types") || key.hasSuffix("layers_block_type")
            // A sentinel also catches duplicate skipped arrays without retaining their contents.
            let value = try reader.value(type: type, keepArray: keepArray,
                                         keepString: key == "general.architecture" || key == "general.name" || key == "dory2.layer_pattern" || key.hasSuffix("hybrid_override_pattern"),
                                         keepKVHeads: key == "nemotron_h_moe.attention.head_count_kv")
            if type == 9 && value == nil { facts[key] = OmittedArray.value }
            else { facts[key] = value ?? NSNull() }
        }
        if let splits = try integer(facts, ["split.count"], allowZero: false), splits > 1 {
            throw RuntimeError("Split GGUF models are not supported by the single-file benchmark runner.")
        }
        var maximumOffset: UInt64 = 0
        var layout = GGUFResidency(tensors: tensors)
        var shape: [UInt64] = []
        for index in 0..<tensors {
            if index % 256 == 0 { try Task.checkCancellation() }
            try reader.prefetch(minimumBytes: (tensors - index) * 32)
            let name = try reader.string(maximum: 1_024)
            let dimensions = try reader.uint(4)
            guard (1...4).contains(dimensions) else { throw RuntimeError("GGUF tensor dimensions are invalid.") }
            shape.removeAll(keepingCapacity: true)
            for _ in 0..<dimensions {
                let length = try reader.uint(8)
                guard length > 0 else { throw RuntimeError("GGUF tensor dimension is zero.") }
                shape.append(length)
            }
            let type = try reader.uint(4), offset = try reader.uint(8)
            layout.record(name: name, shape: shape, type: type, offset: offset)
            maximumOffset = max(maximumOffset, offset)
        }
        if tensors > 0 {
            let alignment = try integer(facts, ["general.alignment"], allowZero: false) ?? 32
            guard alignment <= 65_536, alignment.nonzeroBitCount == 1 else { throw RuntimeError("GGUF alignment is invalid.") }
            let start = try add(reader.offset, UInt64(alignment - 1)) & ~UInt64(alignment - 1)
            guard start < UInt64(size), maximumOffset < UInt64(size) - start else { throw RuntimeError("GGUF tensor offsets exceed the file.") }
            layout.finish(dataBytes: UInt64(size) - start, alignment: UInt64(alignment))
        }
        guard let family = facts["general.architecture"] as? String, !family.isEmpty else {
            throw RuntimeError("GGUF is missing its architecture metadata.")
        }
        let prefix = family + "."
        var config: [String: Any] = [:]
        for (key, value) in facts where key.hasPrefix(prefix) {
            let suffix = String(key.dropFirst(prefix.count))
            if value is OmittedArray && ["attention.head_count_kv", "attention.head_count", "attention.key_length", "attention.value_length"].contains(suffix) { continue }
            config[suffix] = value
        }
        // Nemotron-H MoE uses zero KV heads on Mamba and expert-only layers.
        // Keep the maximum positive head count for a conservative variable-width bound.
        var attentionLayers: Int?
        if let perLayer = config["attention.head_count_kv"] as? [Int] {
            guard let count = try integer(config, ["block_count"], allowZero: false), count == perLayer.count,
                  let peak = perLayer.max(), peak > 0 else { throw RuntimeError("Invalid per-layer KV head counts.") }
            attentionLayers = perLayer.reduce(0) { $0 + ($1 > 0 ? 1 : 0) }
            config["attention.head_count_kv"] = NSNumber(value: peak)
        }
        let quant: String
        if let encoding = try integer(facts, ["general.file_type"], allowZero: true) {
            let types = [0: "F32", 1: "F16", 2: "Q4_0", 3: "Q4_1", 7: "Q8_0", 8: "Q5_0", 9: "Q5_1", 10: "Q2_K", 11: "Q3_K_S", 12: "Q3_K_M", 13: "Q3_K_L", 14: "Q4_K_S", 15: "Q4_K_M", 16: "Q5_K_S", 17: "Q5_K_M", 18: "Q6_K", 30: "BF16"]
            quant = types[encoding] ?? explicitQuantization(displayName) ?? "GGUF type \(encoding)"
        } else { quant = explicitQuantization(displayName) ?? "unknown" }
        let identity = displayName + " " + (facts["general.name"] as? String ?? "")
        var result = try metadata(family: family, config: config, quantization: quant, bytes: UInt64(size),
                                  variant: variant(identity), identity: identity)
        result.attentionLayers = attentionLayers
        // Qwen3.5-family hybrids allocate token KV only at the declared
        // full-attention interval. Count every appended prediction head too.
        if family == "qwen35", result.architecture == .hybrid, let count = result.layers,
           let interval = try integer(config, ["full_attention_interval"], allowZero: false), interval <= count {
            let extra = try integer(config, ["nextn_predict_layers"], allowZero: true) ?? 0
            guard extra < count else { throw RuntimeError("Invalid prediction layer count.") }
            result.attentionLayers = (count - extra - 1) / interval + 1 + extra
        }
        if family == "qwen4exp", result.layers == 41,
           try integer(config, ["nextn_predict_layers"], allowZero: true) == 1 {
            result.hasNextTokenHead = true
        }
        if family == "dory2", let pattern = config["layer_pattern"] as? String,
           let count = result.layers, count == pattern.utf8.count, pattern.allSatisfy({ "M*-".contains($0) }),
           let start = try integer(config, ["input_layer_count"], allowZero: true), start <= count,
           let span = try integer(config, ["recurrent_layer_count"], allowZero: false), span <= count - start,
           let end = try integer(config, ["output_layer_count"], allowZero: true), end == count - start - span {
            result.attentionLayers = pattern.utf8.count { $0 == 42 }
            result.repeatedAttentionLayers = pattern.utf8.dropFirst(start).prefix(span).count { $0 == 42 }
        }
        layout.apply(to: &result)
        return result
    }

    static func variant(_ name: String) -> BenchmarkVariant {
        let words = Set(name.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
        if !words.isDisjoint(with: ["heretic"]) { return .heretic }
        if !words.isDisjoint(with: ["apostate"]) { return .apostate }
        if !words.isDisjoint(with: ["abliterated", "abliteration"]) { return .abliterated }
        if !words.isDisjoint(with: ["uncensored"]) { return .uncensored }
        if !words.isDisjoint(with: ["modified", "finetuned", "finetune"]) || name.lowercased().contains("fine-tuned") { return .modified }
        return .unspecified
    }

    static func memory(_ metadata: BenchmarkMetadata, engine: RuntimeID, context: Int) throws -> BenchmarkMemory {
        guard context > 0 else { throw RuntimeError("Benchmark context must be positive.") }
        if let limit = metadata.contextLimit, context > limit { throw RuntimeError("Requested context exceeds the model's declared limit.") }
        guard metadata.weightBytes > 0 else { throw RuntimeError("Model weight size is unavailable.") }
        let layers = metadata.layers ?? 64, heads = metadata.kvHeads ?? 8, dimension = metadata.headDimension ?? 128
        let loops = metadata.architecture == .looped ? (metadata.loops ?? 1) : 1
        guard layers > 0, heads > 0, dimension > 0, loops > 0 else { throw RuntimeError("Invalid attention geometry for memory estimation.") }
        let attention = metadata.attentionLayers ?? layers
        let repeated = metadata.repeatedAttentionLayers ?? attention
        guard (1...layers).contains(attention), (0...attention).contains(repeated) else {
            throw RuntimeError("Invalid attention layer layout.")
        }
        let passes = try add(UInt64(attention), multiply(UInt64(repeated), UInt64(loops - 1)))
        var kv = passes
        for factor in [heads, dimension, context, 4] { kv = try multiply(kv, UInt64(factor)) }
        let mlxEngines: Set<RuntimeID> = [.mlx, .splash, .splish, .omlx, .mtplx, .rapidMLX, .mlxServe, .streamlx, .vllmMLX, .rmlx, .gmlx, .mlxOmni, .mlxOpenAI]
        let mlx = mlxEngines.contains(engine)
        let runtime = UInt64(mlx ? 768 : 512) * 1_024 * 1_024
        // All stored experts remain resident; active experts affect compute, not weight residency.
        let workspace = metadata.weightBytes / (mlx ? 8 : 10)
        let total = try add(try add(metadata.weightBytes, workspace), try add(runtime, kv))
        var assumptions = ["All on-disk weight bytes resident (including container headers); no active-expert discount.",
                           "\(engine.rawValue) runtime overhead: \(mlx ? 768 : 512) MiB plus \(mlx ? 12.5 : 10)% weight workspace.",
                           "KV: \(context) tokens × \(passes) attention passes × up to \(heads) KV heads × \(dimension) dimensions × K/V × 2 bytes; no cache quantization."]
        if metadata.layers == nil || metadata.kvHeads == nil || metadata.headDimension == nil {
            assumptions.append("Missing attention geometry uses conservative defaults: 64 layers, 8 KV heads, 128 dimensions for unspecified fields.")
        }
        if [.hybrid, .hybridMoE, .looped, .unknown].contains(metadata.architecture) {
            assumptions.append("\(attention) of \(layers) layers budgeted for attention per base pass. Recurrent states use the runtime/workspace allowance.")
        }
        if metadata.architecture == .looped && metadata.loops == nil {
            assumptions.append("Loop count is undeclared: one cache pass estimated; actual recurrent execution may require more.")
        }
        assumptions.append("Estimate, not a fit guarantee; excludes OS headroom and separate projectors.")
        return BenchmarkMemory(estimatedBytes: total, assumptions: assumptions, kvBytes: kv)
    }

    private static func snapshot(_ url: URL, displayName: String) throws -> BenchmarkMetadata {
        var config = try json(url.appendingPathComponent("config.json"))
        // Multimodal wrappers place authoritative language geometry inside text_config.
        var depth = 0
        while let child = ["text_config", "language_config", "llm_config", "decoder"].compactMap({ config[$0] as? [String: Any] }).first {
            depth += 1
            guard depth <= 8 else { throw RuntimeError("Model configuration nesting exceeds inspection limits.") }
            config.merge(child) { _, child in child }
            for key in ["text_config", "language_config", "llm_config", "decoder"] { config.removeValue(forKey: key) }
            // Retain nested wrappers from the child for the next iteration.
            for key in ["text_config", "language_config", "llm_config", "decoder"] where child[key] != nil { config[key] = child[key] }
        }
        var shards: [URL]
        let indexURL = url.appendingPathComponent("model.safetensors.index.json")
        if FileManager.default.fileExists(atPath: indexURL.path) {
            let index = try json(indexURL)
            guard let map = index["weight_map"] as? [String: String], !map.isEmpty else { throw RuntimeError("Invalid safetensors shard index.") }
            let names = Set(map.values)
            guard names.allSatisfy({ !$0.isEmpty && $0 == URL(fileURLWithPath: $0).lastPathComponent && $0.hasSuffix(".safetensors") }) else {
                throw RuntimeError("Safetensors index must reference local shard filenames.")
            }
            shards = names.sorted().map { url.appendingPathComponent($0) }
        } else {
            shards = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey])
                .filter { $0.pathExtension == "safetensors" }
        }
        guard !shards.isEmpty else { throw RuntimeError("MLX snapshot has no safetensors weights.") }
        var bytes: UInt64 = 0
        for (index, shard) in shards.enumerated() {
            if index % 256 == 0 { try Task.checkCancellation() }
            let values = try shard.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true, let size = values.fileSize, size > 0 else { throw RuntimeError("MLX weight shard is missing or empty.") }
            bytes = try add(bytes, UInt64(size))
        }
        let family = config["model_type"] as? String ?? (config["architectures"] as? [String])?.first ?? "unknown"
        var quant = "unknown"
        if let q = config["quantization"] as? [String: Any] ?? config["quantization_config"] as? [String: Any] {
            if let bits = try integer(q, ["bits", "weight_bits"], allowZero: false) {
                quant = "\(bits)-bit"
                if let mode = q["mode"] as? String ?? q["quant_method"] as? String { quant += " \(mode)" }
            } else if let method = q["quant_method"] as? String { quant = method }
        } else if let dtype = config["torch_dtype"] as? String ?? config["dtype"] as? String { quant = dtype }
        return try metadata(family: family, config: config, quantization: quant, bytes: bytes, variant: variant(displayName), identity: displayName)
    }

    private static func metadata(family: String, config: [String: Any], quantization: String, bytes: UInt64, variant: BenchmarkVariant, identity: String) throws -> BenchmarkMetadata {
        let experts = try integer(config, ["expert_count", "num_experts", "num_local_experts", "n_routed_experts", "moe_num_experts"], allowZero: true)
        let active = try integer(config, ["expert_used_count", "num_experts_per_tok", "num_experts_per_token", "num_selected_experts", "moe_top_k"], allowZero: true)
        if let experts, let active, active > experts { throw RuntimeError("Active expert count exceeds total experts.") }
        let loops = try integer(config, ["loop_count", "num_loops", "num_iterations", "num_recurrent_steps", "recurrent_steps", "mean_recurrence"], allowZero: false)
        let layers = try integer(config, ["block_count", "num_hidden_layers", "n_layer", "num_layers"], allowZero: false)
        let heads = try integer(config, ["attention.head_count_kv", "num_key_value_heads", "n_head_kv", "num_kv_heads"], allowZero: false)
            ?? integer(config, ["attention.head_count", "num_attention_heads", "n_head"], allowZero: false)
        var dimension = try integer(config, ["attention.key_length", "head_dim", "attention_head_dim", "kv_channels"], allowZero: false)
        if let valueDimension = try integer(config, ["attention.value_length"], allowZero: false) {
            dimension = max(dimension ?? valueDimension, valueDimension)
        }
        if dimension == nil, let hidden = try integer(config, ["embedding_length", "hidden_size", "d_model", "n_embd"], allowZero: false),
           let attentionHeads = try integer(config, ["attention.head_count", "num_attention_heads", "n_head"], allowZero: false) {
            guard hidden % attentionHeads == 0 else { throw RuntimeError("Hidden size is not divisible by attention head count.") }
            dimension = hidden / attentionHeads
        }
        let context = try integer(config, ["context_length", "max_position_embeddings", "max_sequence_length", "max_seq_len", "seq_length", "n_positions"], allowZero: false)
        let normalized = family.lowercased().replacingOccurrences(of: "-", with: "_")
        let layerTypes = ["layer_types", "block_types", "layers_block_type"].compactMap { config[$0] as? [String] }.flatMap { $0 }.map { $0.lowercased() }
        let pattern = config["hybrid_override_pattern"] as? String ?? ""
        let recurrent = layerTypes.contains { $0.contains("mamba") || $0.contains("ssm") || $0.contains("linear_attention") || $0.contains("recurrent") || $0.contains("conv") }
        let attention = layerTypes.contains { $0.contains("attention") && !$0.contains("linear") }
        let knownHybrid = ["nemotron_h", "nemotronhforcausallm", "jamba", "zamba", "zamba2", "bamba", "falcon_h1", "granitemoehybrid", "qwen3_next", "qwen3_5", "qwen3_5_text", "qwen3_5_moe", "qwen3_5_moe_text"].contains(normalized)
        let hasState = config.keys.contains { $0.hasPrefix("ssm.") || $0.hasPrefix("mamba_") } || config["ssm_cfg"] != nil
        let qwen4 = BenchmarkSuite.isQwen4(normalized)
        let hybrid = qwen4 || knownHybrid || normalized == "nemotron_h_moe" || (recurrent && attention) || (hasState && (heads != nil)) || (!pattern.isEmpty && pattern.contains("M") && pattern.contains("*"))
        let identityWords = Set(identity.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
        let nemotronMoE = normalized == "nemotron_h_moe" || (normalized == "nemotron_h" && !identityWords.isDisjoint(with: ["cascade", "edama", "30b"]))
        let knownMoE: Set<String> = ["qwen2moe", "qwen2_moe", "qwen3moe", "qwen3_moe", "qwen3_next", "qwen3_5_moe", "qwen3_5_moe_text", "deepseek2", "deepseek_v2", "deepseek_v3", "mixtral", "jamba", "granitemoe", "granitemoehybrid", "dbrx", "olmoe", "gpt_oss"]
        let moe = (experts ?? 0) > 1 || (experts == nil && ((active ?? 0) > 0 || qwen4 || nemotronMoE || knownMoE.contains(normalized)))
        let denseFamilies: Set<String> = ["llama", "qwen", "qwen2", "qwen3", "qwen3_8", "qwen3.8", "qwen38", "gemma", "gemma2", "gemma3", "gemma4", "mistral", "phi", "phi3", "phi4", "gpt2", "gpt_neox", "cohere", "cohere2", "olmo", "olmo2", "muse_glimmer"]
        let architecture: BenchmarkArchitecture
        if normalized == "dory2" || (loops ?? 0) > 1 { architecture = .looped }
        else if hybrid { architecture = moe ? .hybridMoE : .hybrid }
        else if moe { architecture = .moe }
        else if denseFamilies.contains(normalized) || (experts != nil && layers != nil && heads != nil) { architecture = .dense }
        else { architecture = .unknown }
        return BenchmarkMetadata(family: family, architecture: architecture, variant: variant, quantization: quantization, weightBytes: bytes,
                                 contextLimit: context, experts: experts, activeExperts: active, loops: loops, layers: layers, kvHeads: heads, headDimension: dimension)
    }

    private static func explicitQuantization(_ name: String) -> String? {
        let pattern = #"(?i)(?:^|[^A-Z0-9])((?:IQ|Q)[2-8]_[A-Z0-9_]+|BF16|F16|F32)(?=$|[^A-Z0-9_])"#
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
              let range = Range(match.range(at: 1), in: name) else { return nil }
        return String(name[range]).uppercased()
    }

    private static func integer(_ values: [String: Any], _ keys: [String], allowZero: Bool) throws -> Int? {
        for key in keys {
            guard let value = values[key] else { continue }
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, number.doubleValue >= (allowZero ? 0 : 1),
                  number.doubleValue < Double(Int.max), number.doubleValue.rounded(.towardZero) == number.doubleValue else {
                throw RuntimeError("Model metadata \(key) must be a \(allowZero ? "nonnegative" : "positive") integer.")
            }
            return number.intValue
        }
        return nil
    }

    private static func json(_ url: URL) throws -> [String: Any] {
        let url = url.resolvingSymlinksInPath()
        let size = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard size.isRegularFile == true, let bytes = size.fileSize, bytes <= 16 * 1_024 * 1_024 else { throw RuntimeError("Model JSON configuration exceeds inspection limits.") }
        guard let value = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else { throw RuntimeError("Model configuration must be a JSON object.") }
        return value
    }

    private static func add(_ a: UInt64, _ b: UInt64) throws -> UInt64 {
        let result = a.addingReportingOverflow(b)
        guard !result.overflow else { throw RuntimeError("Model memory size exceeds supported limits.") }
        return result.partialValue
    }

    private static func multiply(_ a: UInt64, _ b: UInt64) throws -> UInt64 {
        let result = a.multipliedReportingOverflow(by: b)
        guard !result.overflow else { throw RuntimeError("Model memory size exceeds supported limits.") }
        return result.partialValue
    }

    /// Buffered metadata reader: skips fixed arrays in O(1), string payloads without allocating.
    private final class HeaderReader {
        let file: FileHandle
        let size: UInt64
        var offset: UInt64 = 0
        private var buffer = Data()
        private var bufferStart: UInt64 = 0
        private var elements: UInt64 = 0
        private let limit: UInt64 = 512 * 1_024 * 1_024

        init(url: URL, size: UInt64) throws { file = try FileHandle(forReadingFrom: url); self.size = size }

        func skip(_ count: UInt64) throws {
            guard offset <= size, count <= size - offset, offset <= limit, count <= limit - offset else { throw RuntimeError("Truncated or oversized GGUF metadata.") }
            offset += count
        }

        private func fill(_ start: UInt64, count: Int) throws {
            if start < bufferStart || start + UInt64(count) > bufferStart + UInt64(buffer.count) {
                try file.seek(toOffset: start)
                buffer = try file.read(upToCount: count) ?? Data()
                bufferStart = start
            }
            guard start + UInt64(count) <= bufferStart + UInt64(buffer.count) else { throw RuntimeError("Truncated GGUF metadata.") }
        }

        func prefetch(minimumBytes: UInt64) throws {
            if offset >= bufferStart && offset <= bufferStart + UInt64(buffer.count),
               bufferStart + UInt64(buffer.count) - offset >= 8 { return }
            // Only prefetch bytes guaranteed by the remaining header entries, never tensor data.
            let count = min(65_536, minimumBytes, size - offset, limit - offset)
            try fill(offset, count: Int(count))
        }

        func bytes(_ count: Int) throws -> Data {
            let start = offset
            try skip(UInt64(count))
            try fill(start, count: count)
            let index = Int(start - bufferStart)
            return buffer.subdata(in: index..<(index + count))
        }

        func uint(_ width: Int) throws -> UInt64 {
            let start = offset
            try skip(UInt64(width))
            try fill(start, count: width)
            let index = Int(start - bufferStart)
            return buffer.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> UInt64 in
                var result: UInt64 = 0
                for byte in 0..<width { result |= UInt64(bytes[index + byte]) << (8 * byte) }
                return result
            }
        }

        func string(maximum: UInt64 = 65_536) throws -> String {
            let length = try uint(8)
            guard length <= maximum, let value = String(data: try bytes(Int(length)), encoding: .utf8) else { throw RuntimeError("GGUF metadata string is invalid or oversized.") }
            return value
        }

        func skipString() throws { try skip(try uint(8)) }

        func value(type: UInt64, keepArray: Bool, keepString: Bool = false, keepKVHeads: Bool = false, depth: Int = 0) throws -> Any? {
            switch type {
            case 0: return NSNumber(value: try uint(1))
            case 1: return NSNumber(value: Int8(bitPattern: UInt8(try uint(1))))
            case 2: return NSNumber(value: try uint(2))
            case 3: return NSNumber(value: Int16(bitPattern: UInt16(try uint(2))))
            case 4: return NSNumber(value: try uint(4))
            case 5: return NSNumber(value: Int32(bitPattern: UInt32(try uint(4))))
            case 6: return NSNumber(value: Float(bitPattern: UInt32(try uint(4))))
            case 7:
                let flag = try uint(1)
                guard flag <= 1 else { throw RuntimeError("GGUF boolean value is invalid.") }
                return NSNumber(value: flag == 1)
            case 8:
                if keepString { return try string() }
                try skipString()
                return nil
            case 9:
                guard depth < 4 else { throw RuntimeError("GGUF array nesting exceeds inspection limits.") }
                let elementType = try uint(4), count = try uint(8)
                guard elementType <= 12, count <= 16_777_216, elements <= 16_777_216 - count else { throw RuntimeError("GGUF array exceeds inspection limits.") }
                elements += count
                if keepKVHeads, elementType == 4 || elementType == 5 {
                    guard (1...4096).contains(count) else { throw RuntimeError("Invalid KV layer count.") }
                    var heads: [Int] = []
                    heads.reserveCapacity(Int(count))
                    for _ in 0..<count {
                        let n = try uint(4)
                        guard n <= 65536 else { throw RuntimeError("Invalid per-layer KV head count.") }
                        heads.append(Int(n))
                    }
                    return heads
                }
                let widths: [UInt64: UInt64] = [0: 1, 1: 1, 2: 2, 3: 2, 4: 4, 5: 4, 6: 4, 7: 1, 10: 8, 11: 8, 12: 8]
                if let width = widths[elementType] { try skip(try BenchmarkInspector.multiply(count, width)); return nil }
                var strings: [String] = []
                for index in 0..<count {
                    if index % 1_024 == 0 { try Task.checkCancellation() }
                    if elementType == 8 { try prefetch(minimumBytes: (count - index) * 8) }
                    if elementType == 8 {
                        if keepArray && count <= 4_096 { strings.append(try string()) } else { try skipString() }
                    } else { _ = try value(type: elementType, keepArray: false, depth: depth + 1) }
                }
                return keepArray && count <= 4_096 ? strings : nil
            case 10: return NSNumber(value: try uint(8))
            case 11: return NSNumber(value: Int64(bitPattern: try uint(8)))
            case 12: return NSNumber(value: Double(bitPattern: try uint(8)))
            default: throw RuntimeError("GGUF metadata uses an unknown value type.")
            }
        }
    }
}

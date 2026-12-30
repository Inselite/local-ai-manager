import Foundation
import CoreFoundation
import CryptoKit

/// Local-only admission for the installed Rapid Qwen4 loop/native-MTP paths.
/// Rapid's native MTP injector performs the final, complete tensor-contract check at startup.
struct RapidTuning: Sendable {
    let supportsAdaptive: Bool
    let supportsMTP: Bool
    let supportsLoops: Bool
    let supportsQuantizedKV: Bool
    let adaptiveDigest: String?

    private let model: URL
    private let geometry: Geometry?
    private let adaptivePasses: Int?

    private struct Geometry: Sendable {
        let hidden: Int
        let streams: Int
        let layers: Int
    }

    static func inspect(_ model: URL) throws -> RapidTuning {
        guard model.isFileURL else { throw RuntimeError("Rapid requires a local MLX directory.") }
        let model = model.resolvingSymlinksInPath().standardizedFileURL
        guard try model.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw RuntimeError("Rapid requires a local MLX directory.")
        }
        let config = try object(model.appendingPathComponent("config.json"))
        guard let family = config["model_type"] as? String, !family.isEmpty else {
            throw RuntimeError("The local MLX config is missing model_type.")
        }
        let text = config["text_config"] as? [String: Any] ?? config
        let loopFamily = ["qwen4_exp", "qwen4_moe", "qwen4_moe_text"].contains(family)
        let hidden = integer(text["hidden_size"]), layers = integer(text["num_hidden_layers"])
        let streams = text["hc_count"] == nil ? 4 : integer(text["hc_count"])
        var geometry: Geometry?
        if loopFamily, let hidden, let layers, let streams,
           hidden > 0, hidden <= Int.max / max(streams, 1) / 2, layers > 0, streams > 1 {
            geometry = Geometry(hidden: hidden, streams: streams, layers: layers)
        }
        var adaptivePasses: Int?, adaptiveDigest: String?
        if let geometry {
            // An absent or invalid optional bundled adapter must not disable ordinary decode.
            if let passes = try? validateLoop(model, geometry: geometry, passes: nil, adaptive: true) {
                adaptivePasses = passes
                adaptiveDigest = try sha256(model.appendingPathComponent("loop_adapter_mlx.safetensors"))
            }
        }
        let supportsMTP: Bool
        if ["qwen4_exp", "qwen4_moe"].contains(family), let geometry,
           integer(text["mtp_num_hidden_layers"] ?? config["mtp_num_hidden_layers"]) == 1 {
            supportsMTP = (try? nativeHead(model, geometry: geometry)) == true
        } else { supportsMTP = false }

        // The installed live cache hook swaps exact top-level KVCache only. Qwen4's
        // QSA cache is a CacheList and is deliberately left full precision by Rapid.
        let fullAttention = ["qwen2", "qwen3", "llama", "mistral"].contains(family)
        let heads = integer(text["num_attention_heads"])
        let headWidth = integer(text["head_dim"]) ?? {
            guard let hidden, let heads, heads > 0, hidden % heads == 0 else { return nil }
            return hidden / heads
        }()
        let quantized = fullAttention && (integer(text["sliding_window"]) ?? 0) <= 0
            && text["kv_lora_rank"] == nil && (headWidth.map { $0 > 0 && $0 % 64 == 0 } ?? false)
        return RapidTuning(supportsAdaptive: adaptiveDigest != nil, supportsMTP: supportsMTP,
                           supportsLoops: geometry != nil, supportsQuantizedKV: quantized,
                           adaptiveDigest: adaptiveDigest, model: model, geometry: geometry,
                           adaptivePasses: adaptivePasses)
    }

    /// Extra serve flags only. The caller supplies the model and offline/binding flags.
    func arguments(for settings: ModelEnhancement, adapter: URL?) throws -> [String] {
        guard settings.loop == .off || settings.speculation == .off else {
            throw RuntimeError("Rapid cannot combine loop adapters and speculative decoding.")
        }
        guard settings.speculation != .dflash2 else {
            throw RuntimeError("Rapid DFlash requires a separately verified local drafter; none is configured.")
        }
        let current = try Self.inspect(model)
        var args: [String] = []
        switch settings.kv {
        case .auto: break
        case .bf16: args += ["--kv-cache-dtype", "bf16"]
        case .int8, .int4:
            guard current.supportsQuantizedKV else {
                throw RuntimeError("This local model has no verified Rapid int8/int4 live KV-cache path.")
            }
            args += ["--kv-cache-dtype", settings.kv.rawValue]
        case .nvfp4: throw RuntimeError("Rapid supports bf16, int8 and int4 KV caches, not NVFP4.")
        }
        if settings.loop == .off {
            guard adapter == nil, settings.adapterSHA256 == nil else {
                throw RuntimeError("A loop adapter digest or directory requires a loop selection.")
            }
            // Omitting --loop permits Rapid to activate a bundled adapter automatically.
            args += ["--loop", "1"]
            if settings.speculation == .off { return args + ["--no-spec-decode"] }
            guard current.supportsMTP else {
                throw RuntimeError("Native Rapid MTP requires a one-layer Qwen4 head with local mtp.* weights.")
            }
            let payload: [String: Any] = ["method": "mtp", "model": model.path,
                                          "num_speculative_tokens": 1, "disable_auto_k": true]
            let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes])
            return args + ["--speculative-config", String(decoding: data, as: UTF8.self)]
        }
        guard let geometry = current.geometry else {
            throw RuntimeError("Rapid loops require a locally compatible Qwen4 model config.")
        }
        let folder: URL, passes: Int
        if settings.loop == .adaptive {
            guard let digest = adaptiveDigest, current.adaptiveDigest == digest,
                  settings.adapterSHA256 == digest, let count = current.adaptivePasses else {
                throw RuntimeError("Adaptive looping requires the selected, unchanged compatible bundled adapter SHA256.")
            }
            if let adapter, !adapter.isFileURL || adapter.resolvingSymlinksInPath().standardizedFileURL != model {
                throw RuntimeError("Adaptive looping uses only the verified adapter bundled in the local model directory.")
            }
            folder = model
            passes = count
            _ = try Self.validateLoop(folder, geometry: geometry, passes: passes, adaptive: true)
        } else {
            passes = settings.loop == .two ? 2 : 3
            guard let adapter, adapter.isFileURL,
                  settings.adapterSHA256 == (try LoopAdapterStore.digest(passes)) else {
                throw RuntimeError("Fixed looping requires its matching verified adapter and pinned SHA256.")
            }
            folder = adapter.resolvingSymlinksInPath().standardizedFileURL
            _ = try Self.validateLoop(folder, geometry: geometry, passes: passes, adaptive: false)
            guard try Self.sha256(folder.appendingPathComponent("loop_adapter_mlx.safetensors")) == settings.adapterSHA256 else {
                throw RuntimeError("The fixed loop adapter weights do not match the pinned SHA256.")
            }
        }
        return args + ["--no-spec-decode", "--loop", String(passes), "--loop-adapter", folder.path,
                       settings.loop == .adaptive ? "--loop-adaptive" : "--no-loop-adaptive"]
    }

    private static func validateLoop(_ folder: URL, geometry: Geometry, passes requested: Int?, adaptive: Bool) throws -> Int {
        guard try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw RuntimeError("A Rapid loop adapter must be a local directory.")
        }
        let meta = try object(folder.appendingPathComponent("loop_adapter_mlx.json"))
        guard meta["format"] as? String == "mlx_serve_looped_qwen4_exp_v1",
              let passes = integer(meta["num_passes"]), (2...3).contains(passes),
              requested == nil || requested == passes,
              meta["loop_cd_omega"] == nil || (meta["loop_cd_omega"] as? NSNumber)?.doubleValue == 0,
              meta["mixer_source"] as? String == "core_exit", meta["s_hat_mode"] as? String == "rms_match",
              integer(meta["hc_count"]) == geometry.streams, integer(meta["hidden_size"]) == geometry.hidden,
              let start = integer(meta["core_start"]), let end = integer(meta["core_end"]),
              0 <= start, start < end, end <= geometry.layers,
              let values = meta["mixer_layers"] as? [Any] else {
            throw RuntimeError("Rapid loop adapter metadata does not match the local model.")
        }
        let mixers = values.compactMap(integer)
        guard mixers.count == values.count, Set(mixers).count == mixers.count,
              mixers.allSatisfy({ start <= $0 && $0 < end }),
              meta["delta_rms_match"] == nil || boolean(meta["delta_rms_match"]) != nil else {
            throw RuntimeError("Rapid loop adapter mixer geometry is invalid.")
        }
        let policy = meta["cache_policy"] as? String ?? "multi_pass"
        guard meta["cache_policy"] == nil || meta["cache_policy"] is String,
              ["multi_pass", "commit_p1", "commit_p1_1x_anchor"].contains(policy) else {
            throw RuntimeError("Rapid loop adapter cache policy is unsupported.")
        }
        if let syndrome = meta["syndrome_early_exit"], !(syndrome is [String: Any]) {
            throw RuntimeError("Rapid loop syndrome metadata must be an object.")
        }
        if adaptive {
            guard geometry.streams == 4, policy == "commit_p1" || policy == "commit_p1_1x_anchor",
                  let syndrome = meta["syndrome_early_exit"] as? [String: Any] else {
                throw RuntimeError("Adaptive Rapid loops require four-stream commit_p1 syndrome metadata.")
            }
            let thresholds: [Any]
            if let raw = syndrome["taus"] {
                guard let array = raw as? [Any] else { throw RuntimeError("Rapid syndrome taus must be an array.") }
                thresholds = array
            } else { thresholds = (1..<passes).compactMap { syndrome["tau_p\($0)"] } }
            guard thresholds.count >= passes - 1,
                  thresholds.allSatisfy({ value in
                      guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return false }
                      return number.doubleValue.isFinite
                  }) else {
                throw RuntimeError("Adaptive Rapid loops require a finite threshold for every extra pass.")
            }
        }
        let header = try TensorHeader(folder.appendingPathComponent("loop_adapter_mlx.safetensors"))
        var used = Set<String>()
        let width = geometry.streams * geometry.hidden
        func tensor(_ name: String, _ shape: [Int]? = nil) throws -> Tensor {
            guard let tensor = header.tensors[name], ["F32", "F16", "BF16"].contains(tensor.dtype),
                  shape == nil || tensor.shape == shape else {
                throw RuntimeError("Rapid loop adapter tensor is missing or incompatible: \(name)")
            }
            used.insert(name)
            return tensor
        }
        func vector(_ name: String) throws { _ = try tensor(name, [geometry.streams, geometry.hidden]) }
        func projection(_ name: String, _ input: Int) throws {
            let first = try tensor(name + "_a_t")
            guard first.shape.count == 2, first.shape[0] == input, first.shape[1] > 0 else {
                throw RuntimeError("Rapid loop adapter projection geometry is invalid.")
            }
            _ = try tensor(name + "_b_t", [first.shape[1], width])
        }
        try projection("workspace_entry.entry", 2 * width)
        try vector("workspace_entry.norm_a.weight")
        try vector("workspace_entry.norm_s.weight")
        for mixer in mixers {
            try projection("mixer.\(mixer).mix", width)
            try vector("mixer.\(mixer).norm.weight")
        }
        let suffix = boolean(meta["delta_rms_match"]) == true && boolean(meta["gate_folded"]) != true ? "_tanh" : ""
        for pass in 1..<passes {
            try vector("pass.\(pass).workspace_entry.gs_tanh")
            try vector("pass.\(pass).workspace_entry.gm\(suffix)")
            for mixer in mixers {
                try vector("pass.\(pass).mixer.\(mixer).gamma\(suffix)")
                try vector("pass.\(pass).mixer.\(mixer).one_plus_dkappa\(suffix)")
            }
        }
        for (name, tensor) in header.tensors where !used.contains(name) {
            let pattern = #"^pass\.\d+\.(?:workspace_entry\.gm|mixer\.\d+\.(?:gamma|one_plus_dkappa))(?:_tanh)?$"#
            let counterpart = name.hasSuffix("_tanh") ? String(name.dropLast(5)) : name + "_tanh"
            if name.range(of: pattern, options: .regularExpression) != nil && used.contains(counterpart) { continue }
            guard try header.isZero(tensor) else { throw RuntimeError("Rapid loop adapter has unsupported nonzero tensor \(name).") }
        }
        return passes
    }

    private static func nativeHead(_ folder: URL, geometry: Geometry) throws -> Bool {
        var tensors: [String: Tensor] = [:]
        let index = folder.appendingPathComponent("model.safetensors.index.json")
        let all: [String: String]?
        if FileManager.default.fileExists(atPath: index.path) {
            guard let map = try object(index)["weight_map"] as? [String: String] else { return false }
            all = map
        } else {
            tensors = try TensorHeader(folder.appendingPathComponent("model.safetensors")).tensors
            all = nil
        }
        let names = all.map { Array($0.keys) } ?? Array(tensors.keys)
        // Compare the entire predictor decoder/mixer against this exact target's
        // QSA decoder/mixer, not just an advertised architecture or MTP key prefix.
        guard let attention = names.sorted().first(where: {
            $0.range(of: #"^(language_model\.)?model\.layers\.[0-9]+\.self_attn\."#, options: .regularExpression) != nil
        }), let boundary = attention.range(of: ".self_attn."),
              let layerBoundary = attention.range(of: ".layers.") else { return false }
        let layer = String(attention[..<boundary.lowerBound]) + "."
        let mixer = String(attention[..<layerBoundary.lowerBound]) + ".hyper_connection_mixer."
        let selected = names.filter { $0.hasPrefix("mtp.") || $0.hasPrefix(layer) || $0.hasPrefix(mixer) }
        if let all {
            let files = Set(selected.compactMap { all[$0] })
            for name in files {
                guard !name.isEmpty, name == (name as NSString).lastPathComponent, name.hasSuffix(".safetensors") else { return false }
                let header = try TensorHeader(folder.appendingPathComponent(name))
                for key in selected where all[key] == name {
                    guard let tensor = header.tensors[key] else { return false }
                    tensors[key] = tensor
                }
            }
        }
        let floatTypes = ["F32", "F16", "BF16"]
        guard let embeddingNorm = tensors["mtp.pre_fc_norm_embedding.weight"],
              let hiddenNorm = tensors["mtp.pre_fc_norm_hidden.weight"],
              embeddingNorm.shape == [geometry.hidden], hiddenNorm.shape == [geometry.streams * geometry.hidden],
              floatTypes.contains(embeddingNorm.dtype), floatTypes.contains(hiddenNorm.dtype) else { return false }
        var expected: Set<String> = ["mtp.pre_fc_norm_embedding.weight", "mtp.pre_fc_norm_hidden.weight"]
        for name in ["mtp.fc_embedding", "mtp.fc_hidden"] {
            guard let weight = tensors[name + ".weight"], weight.shape.count == 2, weight.shape[0] == geometry.hidden else { return false }
            expected.insert(name + ".weight")
            if let scales = tensors[name + ".scales"] {
                guard weight.dtype == "U32", floatTypes.contains(scales.dtype),
                      scales.shape.count == 2, scales.shape[0] == geometry.hidden,
                      scales.shape[1] > 0, geometry.hidden % scales.shape[1] == 0,
                      weight.shape[1] > 0, weight.shape[1] <= geometry.hidden,
                      weight.shape[1] <= Int.max / 32,
                      [2, 4, 8].contains(weight.shape[1] * 32 / geometry.hidden),
                      weight.shape[1] * 32 % geometry.hidden == 0 else { return false }
                expected.insert(name + ".scales")
                if let biases = tensors[name + ".biases"] {
                    guard biases.shape == scales.shape, biases.dtype == scales.dtype else { return false }
                    expected.insert(name + ".biases")
                }
            } else if weight.shape != [geometry.hidden, geometry.hidden] || !floatTypes.contains(weight.dtype) { return false }
        }
        let baseLayer = tensors.filter { $0.key.hasPrefix(layer) }
        guard ["self_attn.", "mlp.", "attn_hyper_connection.", "mlp_hyper_connection."].allSatisfy({ part in
            baseLayer.keys.contains { $0.hasPrefix(layer + part) }
        }), tensors.keys.contains(where: { $0.hasPrefix(mixer) }) else { return false }
        for (prefix, target) in [(layer, "mtp.layers.0."), (mixer, "mtp.hyper_connection_mixer.")] {
            for (name, tensor) in tensors where name.hasPrefix(prefix) {
                let key = target + name.dropFirst(prefix.count)
                guard let head = tensors[key], head.dtype == tensor.dtype, head.shape == tensor.shape else { return false }
                expected.insert(key)
            }
        }
        return Set(tensors.keys.filter { $0.hasPrefix("mtp.") }) == expected
    }

    private static func object(_ url: URL) throws -> [String: Any] {
        let url = url.resolvingSymlinksInPath()
        let size = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard size.isRegularFile == true, let count = size.fileSize, count > 0, count <= 16 * 1024 * 1024,
              let result = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else {
            throw RuntimeError("Invalid local Rapid metadata: \(url.lastPathComponent)")
        }
        return result
    }

    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              !["f", "d"].contains(String(cString: number.objCType)),
              let value = Int(number.stringValue) else { return nil }
        return value
    }

    private static func boolean(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private static func sha256(_ file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var digest = SHA256()
        while let block = try handle.read(upToCount: 1024 * 1024), !block.isEmpty { digest.update(data: block) }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private struct Tensor {
        let dtype: String
        let shape: [Int]
        let start: UInt64
        let end: UInt64
    }

    /// Reads only bounded safetensors headers, never model tensor payloads.
    private struct TensorHeader {
        let file: URL
        let payload: UInt64
        let tensors: [String: Tensor]

        init(_ file: URL) throws {
            let file = file.resolvingSymlinksInPath()
            self.file = file
            let attributes = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard attributes.isRegularFile == true, let count = attributes.fileSize, count >= 10 else {
                throw RuntimeError("Rapid weights must be a nonempty local safetensors file.")
            }
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            guard let prefix = try handle.read(upToCount: 8), prefix.count == 8 else { throw RuntimeError("Truncated safetensors header.") }
            let length = prefix.enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * $1.offset) }
            guard length >= 2, length <= 16 * 1024 * 1024, length <= UInt64(count) - 8,
                  let data = try handle.read(upToCount: Int(length)), data.count == Int(length),
                  let entries = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw RuntimeError("Invalid safetensors header.")
            }
            payload = length + 8
            var tensors: [String: Tensor] = [:]
            let sizes = ["BOOL": 1, "U8": 1, "I8": 1, "F8_E4M3": 1, "F8_E5M2": 1,
                         "U16": 2, "I16": 2, "F16": 2, "BF16": 2, "U32": 4, "I32": 4, "F32": 4,
                         "U64": 8, "I64": 8, "F64": 8]
            for (name, value) in entries where name != "__metadata__" {
                guard let entry = value as? [String: Any], let dtype = entry["dtype"] as? String, let bytes = sizes[dtype],
                      let rawShape = entry["shape"] as? [Any], let rawOffsets = entry["data_offsets"] as? [Any],
                      rawOffsets.count == 2, let start = RapidTuning.integer(rawOffsets[0]), let end = RapidTuning.integer(rawOffsets[1]),
                      start >= 0, end >= start, UInt64(end) <= UInt64(count) - payload else {
                    throw RuntimeError("Invalid safetensors tensor entry.")
                }
                let shape = rawShape.compactMap(RapidTuning.integer)
                guard shape.count == rawShape.count, shape.allSatisfy({ $0 >= 0 }) else { throw RuntimeError("Invalid safetensors tensor shape.") }
                var expected = bytes
                for dimension in shape {
                    let product = expected.multipliedReportingOverflow(by: dimension)
                    guard !product.overflow else { throw RuntimeError("Safetensors tensor shape overflows.") }
                    expected = product.partialValue
                }
                guard expected == end - start else { throw RuntimeError("Safetensors tensor bytes do not match its shape.") }
                tensors[name] = Tensor(dtype: dtype, shape: shape, start: UInt64(start), end: UInt64(end))
            }
            var end: UInt64 = 0
            for tensor in tensors.values.sorted(by: { $0.start == $1.start ? $0.end < $1.end : $0.start < $1.start }) {
                guard tensor.start == end else { throw RuntimeError("Safetensors tensor payloads overlap or have gaps.") }
                end = tensor.end
            }
            guard !tensors.isEmpty, end == UInt64(count) - payload else { throw RuntimeError("Safetensors payload is incomplete.") }
            self.tensors = tensors
        }

        func isZero(_ tensor: Tensor) throws -> Bool {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            try handle.seek(toOffset: payload + tensor.start)
            var left = tensor.end - tensor.start
            while left > 0 {
                guard let data = try handle.read(upToCount: Int(min(left, 65536))), !data.isEmpty else { return false }
                if data.contains(where: { $0 != 0 }) { return false }
                left -= UInt64(data.count)
            }
            return true
        }
    }
}

import Foundation
import CryptoKit

enum RapidTuningChecks {
    static func run(home: String) async throws {
        func check(_ condition: Bool, _ message: String = "Unexpected Rapid tuning result", line: UInt = #line) {
            precondition(condition, message, line: line)
        }
        let fm = FileManager.default
        let root = URL(fileURLWithPath: home).appendingPathComponent("rapid-tuning-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        func json(_ object: [String: Any], _ url: URL) throws {
            try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: url)
        }
        func rejected(_ action: () throws -> Void) {
            do { try action(); preconditionFailure("Unsupported Rapid tuning was accepted") }
            catch {}
        }
        func fixture(_ name: String, _ family: String = "qwen4_exp") throws -> URL {
            let folder = root.appendingPathComponent(name)
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            try json(["model_type": family, "text_config": ["hidden_size": 2, "num_hidden_layers": 4,
                      "hc_count": 4, "mtp_num_hidden_layers": 1]], folder.appendingPathComponent("config.json"))
            return folder.resolvingSymlinksInPath().standardizedFileURL
        }
        func tensors(_ shapes: [String: [Int]], _ url: URL) throws {
            var header: [String: Any] = [:]
            var offset = 0
            for name in shapes.keys.sorted() {
                let shape = shapes[name]!
                let count = shape.reduce(4, *)
                header[name] = ["dtype": "F32", "shape": shape, "data_offsets": [offset, offset + count]]
                offset += count
            }
            let encoded = try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])
            var size = UInt64(encoded.count).littleEndian
            var data = withUnsafeBytes(of: &size) { Data($0) }
            data.append(encoded)
            data.append(Data(repeating: 0, count: offset))
            try data.write(to: url)
        }
        func loopManifest(passes: Int = 2) -> [String: Any] {
            ["format": "mlx_serve_looped_qwen4_exp_v1", "num_passes": passes,
             "hidden_size": 2, "hc_count": 4, "core_start": 0, "core_end": 4,
             "mixer_layers": [1], "mixer_source": "core_exit", "s_hat_mode": "rms_match",
             "cache_policy": "commit_p1", "delta_rms_match": false,
             "syndrome_early_exit": ["enabled": true, "taus": [0.1, 0.2]]]
        }
        func loopWeights(passes: Int = 2) -> [String: [Int]] {
            var result = ["workspace_entry.entry_a_t": [16, 1], "workspace_entry.entry_b_t": [1, 8],
                          "workspace_entry.norm_a.weight": [4, 2], "workspace_entry.norm_s.weight": [4, 2],
                          "mixer.1.mix_a_t": [8, 1], "mixer.1.mix_b_t": [1, 8], "mixer.1.norm.weight": [4, 2]]
            for pass in 1..<passes {
                for name in ["workspace_entry.gs_tanh", "workspace_entry.gm", "mixer.1.gamma", "mixer.1.one_plus_dkappa"] {
                    result["pass.\(pass).\(name)"] = [4, 2]
                }
            }
            return result
        }
        func bundled(_ folder: URL, passes: Int = 2) throws {
            try json(loopManifest(passes: passes), folder.appendingPathComponent("loop_adapter_mlx.json"))
            try tensors(loopWeights(passes: passes), folder.appendingPathComponent("loop_adapter_mlx.safetensors"))
        }
        func digest(_ url: URL) throws -> String {
            SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
        }

        let model = try fixture("model with spaces")
        let plain = try RapidTuning.inspect(model)
        check(plain.supportsLoops && !plain.supportsAdaptive && plain.adaptiveDigest == nil)
        check(!plain.supportsMTP && !plain.supportsQuantizedKV, "Config-only MTP and QSA KV quantization must not be advertised")
        check(try plain.arguments(for: ModelEnhancement(), adapter: nil) == ["--loop", "1", "--no-spec-decode"])
        var settings = ModelEnhancement()
        settings.kv = .bf16
        check(try plain.arguments(for: settings, adapter: nil) == ["--kv-cache-dtype", "bf16", "--loop", "1", "--no-spec-decode"])
        for kv in [ModelEnhancement.KV.int8, .int4, .nvfp4] {
            settings.kv = kv
            rejected { _ = try plain.arguments(for: settings, adapter: nil) }
        }
        settings = ModelEnhancement()
        for speculation in [ModelEnhancement.Speculation.mtp, .dflash2] {
            settings.speculation = speculation
            rejected { _ = try plain.arguments(for: settings, adapter: nil) }
            settings.loop = .two
            rejected { _ = try plain.arguments(for: settings, adapter: nil) }
            settings.loop = .off
        }
        settings = ModelEnhancement()
        settings.adapterSHA256 = String(repeating: "0", count: 64)
        rejected { _ = try plain.arguments(for: settings, adapter: nil) }
        rejected { _ = try plain.arguments(for: ModelEnhancement(), adapter: model) }
        for loop in [ModelEnhancement.Loop.two, .three, .adaptive] {
            settings.loop = loop
            rejected { _ = try plain.arguments(for: settings, adapter: nil) }
            rejected { _ = try plain.arguments(for: settings, adapter: model) }
        }

        try bundled(model)
        let adaptive = try RapidTuning.inspect(model)
        let weights = model.appendingPathComponent("loop_adapter_mlx.safetensors")
        let expected = try digest(weights)
        check(adaptive.supportsAdaptive && adaptive.adaptiveDigest == expected)
        settings = ModelEnhancement()
        settings.loop = .adaptive
        settings.adapterSHA256 = expected
        let flags = try adaptive.arguments(for: settings, adapter: nil)
        check(flags == ["--no-spec-decode", "--loop", "2", "--loop-adapter", model.path, "--loop-adaptive"])
        check(try adaptive.arguments(for: settings, adapter: model) == flags)
        let other = try fixture("other")
        rejected { _ = try adaptive.arguments(for: settings, adapter: other) }
        settings.adapterSHA256 = nil
        rejected { _ = try adaptive.arguments(for: settings, adapter: nil) }
        settings.adapterSHA256 = String(repeating: "f", count: 64)
        rejected { _ = try adaptive.arguments(for: settings, adapter: nil) }
        settings.adapterSHA256 = expected
        let original = try Data(contentsOf: weights)
        var changed = original
        changed[changed.count - 1] = 1
        try changed.write(to: weights)
        rejected { _ = try adaptive.arguments(for: settings, adapter: nil) }
        try original.write(to: weights)

        // Fixed passes cannot borrow an adaptive digest, even for the same pass count.
        for loop in [ModelEnhancement.Loop.two, .three] {
            settings.loop = loop
            rejected { _ = try adaptive.arguments(for: settings, adapter: model) }
            let passes = loop == .two ? 2 : 3
            settings.adapterSHA256 = try LoopAdapterStore.digest(passes)
            rejected { _ = try adaptive.arguments(for: settings, adapter: model) }
        }
        settings.loop = .adaptive
        settings.adapterSHA256 = expected
        let manifest = model.appendingPathComponent("loop_adapter_mlx.json")
        var invalid = loopManifest()
        for (key, value): (String, Any) in [("hidden_size", 3), ("hc_count", 3), ("num_passes", true),
                                          ("mixer_layers", [1, 1]), ("core_end", 5), ("mixer_source", "unknown"),
                                          ("cache_policy", "multi_pass"), ("syndrome_early_exit", ["taus": []])] {
            invalid = loopManifest()
            invalid[key] = value
            try json(invalid, manifest)
            let inspected = try RapidTuning.inspect(model)
            check(!inspected.supportsAdaptive && inspected.adaptiveDigest == nil)
            rejected { _ = try adaptive.arguments(for: settings, adapter: nil) }
        }
        try json(loopManifest(), manifest)
        var missing = loopWeights()
        missing.removeValue(forKey: "pass.1.workspace_entry.gm")
        try tensors(missing, weights)
        check(try RapidTuning.inspect(model).adaptiveDigest == nil)
        var wrongShape = loopWeights()
        wrongShape["workspace_entry.entry_a_t"] = [15, 1]
        try tensors(wrongShape, weights)
        check(try RapidTuning.inspect(model).adaptiveDigest == nil)
        try Data("not safetensors".utf8).write(to: weights)
        check(try RapidTuning.inspect(model).adaptiveDigest == nil)

        // Native MTP cannot be enabled by config claims, an empty file, or an index-only claim.
        try Data().write(to: model.appendingPathComponent("model.safetensors"))
        check(try !RapidTuning.inspect(model).supportsMTP)
        try json(["weight_map": ["mtp.fc_hidden.weight": "../missing.safetensors"]],
                 model.appendingPathComponent("model.safetensors.index.json"))
        check(try !RapidTuning.inspect(model).supportsMTP)
        let unsupported = try fixture("unsupported", "unknown_model")
        try bundled(unsupported)
        let unknown = try RapidTuning.inspect(unsupported)
        check(!unknown.supportsLoops && !unknown.supportsAdaptive && !unknown.supportsMTP && !unknown.supportsQuantizedKV)
        rejected { _ = try RapidTuning.inspect(URL(string: "https://example.invalid/model")!) }
        rejected { _ = try RapidTuning.inspect(weights) }
        // The native head must mirror every QSA decoder/mixer tensor in this target.
        let native = try fixture("native mtp")
        var nativeShapes: [String: [Int]] = [
            "model.layers.3.self_attn.q_proj.weight": [2, 2],
            "model.layers.3.mlp.gate_proj.weight": [2, 2],
            "model.layers.3.attn_hyper_connection.weight": [2],
            "model.layers.3.mlp_hyper_connection.weight": [2],
            "model.hyper_connection_mixer.weight": [2],
            "mtp.pre_fc_norm_embedding.weight": [2],
            "mtp.pre_fc_norm_hidden.weight": [8],
            "mtp.fc_embedding.weight": [2, 2], "mtp.fc_hidden.weight": [2, 2]
        ]
        for (name, shape) in nativeShapes where name.hasPrefix("model.") {
            let key = name.replacingOccurrences(of: "model.layers.3.", with: "mtp.layers.0.")
                .replacingOccurrences(of: "model.hyper_connection_mixer.", with: "mtp.hyper_connection_mixer.")
            nativeShapes[key] = shape
        }
        let nativeWeights = native.appendingPathComponent("model.safetensors")
        try tensors(nativeShapes, nativeWeights)
        let nativeTuning = try RapidTuning.inspect(native)
        check(nativeTuning.supportsMTP)
        settings = ModelEnhancement()
        settings.speculation = .mtp
        let nativeFlags = try nativeTuning.arguments(for: settings, adapter: nil)
        check(nativeFlags.prefix(3) == ["--loop", "1", "--speculative-config"])
        let payload = try JSONSerialization.jsonObject(with: Data(nativeFlags[3].utf8)) as! [String: Any]
        check(payload["model"] as? String == native.path && payload["method"] as? String == "mtp")
        check(payload["backend"] == nil && !nativeFlags.contains("--no-spec-decode"))
        nativeShapes.removeValue(forKey: "mtp.layers.0.mlp_hyper_connection.weight")
        try tensors(nativeShapes, nativeWeights)
        check(try !RapidTuning.inspect(native).supportsMTP)
        rejected { _ = try nativeTuning.arguments(for: settings, adapter: nil) }
        print("PASS: Rapid local-only tuning, explicit off, adapter integrity, adaptive geometry and unsupported modes")
    }
}

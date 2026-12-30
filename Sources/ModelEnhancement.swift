import Foundation

/// A launch policy, not an alteration to the checkpoint. The serialized form
/// contains no executable, repository, URL or path supplied by a client.
struct ModelEnhancement: Codable, Hashable, Sendable {
    enum Loop: String, Codable, CaseIterable, Sendable {
        case off, two = "2", three = "3", adaptive
        var passes: Int? { Int(rawValue) }
        var title: String {
            switch self { case .off: return "Off"; case .two: return "2×"; case .three: return "3×"; case .adaptive: return "Adaptive" }
        }
    }
    enum Speculation: String, Codable, CaseIterable, Sendable {
        case off, dflash2, mtp
        var title: String {
            switch self { case .off: return "Off"; case .dflash2: return "DFlash2"; case .mtp: return "MTP" }
        }
    }
    enum KV: String, Codable, CaseIterable, Sendable {
        case auto, bf16, int8, int4, nvfp4
        var title: String { self == .auto ? "Engine default" : rawValue.uppercased() }
    }
    var loop: Loop = .off
    var speculation: Speculation = .off
    var kv: KV = .auto
    var adapterSHA256: String? = nil

    var label: String { "Loop \(loop.title) · Speculation \(speculation.title) · KV \(kv.title)" }

    static func parse(_ values: [String: String], engine: RuntimeID, model: BenchmarkModel) throws -> Self? {
        guard engine == .rapidMLX || ["--qwen-loop", "--speculation", "--kv-format"].contains(where: { values[$0] != nil }) else { return nil }
        guard let loop = Loop(rawValue: values["--qwen-loop"] ?? "off"),
              let spec = Speculation(rawValue: values["--speculation"] ?? (engine == .splash ? "dflash2" : "off")),
              let kv = KV(rawValue: values["--kv-format"] ?? "auto"), values["--loops"] == nil else {
            throw RuntimeError("Choose --qwen-loop off|2|3|adaptive, --speculation off|dflash2|mtp and --kv-format auto|bf16|int8|int4|nvfp4. Dory2 --loops is separate.")
        }
        var option = Self(loop: loop, speculation: spec, kv: kv)
        if let passes = loop.passes { option.adapterSHA256 = try LoopAdapterStore.digest(passes) }
        if loop == .adaptive {
            guard engine == .rapidMLX, model.directory else { throw RuntimeError("Adaptive looping requires a compatible Rapid-MLX bundle.") }
            option.adapterSHA256 = try RapidTuning.inspect(model.source).adaptiveDigest
        }
        try option.validateEngine(engine)
        return option
    }

    func validateEngine(_ engine: RuntimeID) throws {
        if let n = loop.passes {
            guard adapterSHA256 == (try LoopAdapterStore.digest(n)) else { throw RuntimeError("The recorded loop adapter is not the pinned release.") }
        } else if loop == .adaptive {
            guard let digest = adapterSHA256, digest.utf8.count == 64, digest.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
                throw RuntimeError("Select a Qwen4 MLX checkpoint with a compatible bundled adaptive adapter.")
            }
        } else if adapterSHA256 != nil { throw RuntimeError("A disabled loop cannot carry an adapter.") }
        switch engine {
        case .splash:
            guard loop != .adaptive, speculation == .dflash2, [.auto, .bf16, .int8, .nvfp4].contains(kv) else {
                throw RuntimeError("Splash needs its local DFlash2 draft, fixed passes and a supported KV format.")
            }
        case .llamaCPP:
            guard loop == .off, speculation != .dflash2, [.auto, .bf16].contains(kv) else {
                throw RuntimeError("The pinned llama.cpp supports embedded MTP, not Qwen4 loop adapters or Splash drafts.")
            }
        case .rapidMLX:
            guard speculation != .dflash2, kv != .nvfp4, loop == .off || speculation == .off else {
                throw RuntimeError("Rapid-MLX cannot combine looping with speculation. Use a supported cache format.")
            }
        default: throw RuntimeError("This engine has no verified enhancement launcher.")
        }
    }

    func validate(engine: RuntimeID, metadata: BenchmarkMetadata, model: URL, draft: URL?) throws {
        try validateEngine(engine)
        guard (engine == .splash) == (draft != nil) else { throw RuntimeError("Missing or unexpected DFlash2 draft.") }
        if engine == .rapidMLX {
            let support = try RapidTuning.inspect(model)
            guard loop == .off || support.supportsLoops,
                  loop != .adaptive || (support.supportsAdaptive && support.adaptiveDigest == adapterSHA256),
                  speculation != .mtp || support.supportsMTP,
                  ![KV.int8, .int4].contains(kv) || support.supportsQuantizedKV else {
                throw RuntimeError("This Rapid-MLX checkpoint does not support the selected options.")
            }
        } else {
            guard metadata.isQwen4GGUF else { throw RuntimeError("Select a Qwen4-35B-A3B GGUF for these options.") }
            if speculation == .mtp && metadata.hasNextTokenHead != true { throw RuntimeError("This GGUF does not include a Qwen4 MTP head.") }
            if let draft { try Self.validateDraft(draft) }
        }
    }

    static func validateDraft(_ url: URL) throws {
        let file = url.appendingPathComponent("config.json").resolvingSymlinksInPath()
        guard let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 1 << 20,
              let c = LibraryScanner.readJSON(file.path), c["hidden_size"] as? Int == 2048,
              c["vocab_size"] as? Int == 248320, let spec = c["dflash_config"] as? [String: Any],
              spec["target_layer_ids"] as? [Int] == [19, 23, 27, 31, 35] else {
            throw RuntimeError("Select the matching Qwen4-35B-A3B DFlash2 folder, not the base model or a Qwen3.8 draft.")
        }
    }

    func launchArguments(engine: RuntimeID, metadata: BenchmarkMetadata, model: URL, draft: URL?,
                         home: URL, thinking: BenchmarkSuite.Thinking, launcher: BenchmarkServer.Launcher) throws -> [String] {
        try validate(engine: engine, metadata: metadata, model: model, draft: draft)
        let adapter = try loop.passes.map { try LoopAdapterStore().snapshot($0, to: home.appendingPathComponent("loop")) }
        switch engine {
        case .splash:
            guard let version = launcher.version, !EngineScanner.isNewer("1.9.3", than: version) else {
                throw RuntimeError("Model enhancements require packaged Splash 1.9.3 or later.")
            }
            var args = ["--reasoning-effort", thinking == .off ? "none" : thinking.rawValue]
            if let adapter { args += ["--loop-adapter", adapter.path] }
            if kv != .auto { args += ["--kv-format", kv.rawValue] }
            return args
        case .llamaCPP:
            guard launcher.llamaBuild == .standard else { throw RuntimeError("Use the verified standard llama.cpp package for enhanced GGUF loads.") }
            var args = ["--spec-type", speculation == .mtp ? "draft-mtp" : "none"]
            if kv == .bf16 { args += ["--cache-type-k", "bf16", "--cache-type-v", "bf16"] }
            return args
        case .rapidMLX:
            var args = try RapidTuning.inspect(model).arguments(for: self, adapter: adapter)
            if thinking == .off { args.append("--no-thinking") }
            return args
        default: throw RuntimeError("Unsupported enhancement engine.")
        }
    }
}

extension BenchmarkMetadata {
    var isQwen4GGUF: Bool {
        family == "qwen4exp" && (layers == 40 || layers == 41) && experts == 256 && activeExperts == 8
    }
}

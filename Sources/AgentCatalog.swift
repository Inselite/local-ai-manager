import CryptoKit
import Darwin
import Foundation

/// Public aliases are selections from the local inventory, never paths accepted from a client.
struct AgentModel: Encodable, Sendable {
    let key: String
    let label: String
    var tuning: AgentTuning
    var choice: AgentChoice
    let winners: [AgentPreset: BenchmarkRecommendation.Option]
    var expected: BenchmarkRecommendation.Option? { winners[choice.preset] }
    var presetName: String {
        choice.preset == .performance && expected == nil ? "Default" : choice.preset.title
    }
    var engine: String { tuning.engine.rawValue }
    var contextWindow: Int { tuning.context }
    var maxTokens: Int { min(2048, contextWindow - 1536) }
    var id: String {
        // OMP displays IDs, whereas Pi displays names. Keep the unique suffix
        // and stay inside the 64-byte chat alias limit in both clients.
        let preset = presetName == "Default" ? "default" : choice.preset.rawValue
        let prefix = "\(engine)-\(preset)-"
        return prefix + String(key.dropLast(9).prefix(64 - prefix.utf8.count - 9)) + String(key.suffix(9))
    }
    var name: String { "\(engine) · \(presetName) · \(label)" }
    let reasoning: Bool
    let libraryKey: String

    // A replacement under the same tag must not reuse the previous resident.
    struct Identity: Equatable, Sendable {
        let pin: String
        let draft: String?
        let installation: String
        let executable: String?
        let tuning: AgentTuning
        let build: String?
    }
    var launchIdentity: Identity {
        Identity(pin: binding.pin.fingerprint, draft: draft?.fingerprint, installation: route.installation,
                 executable: route.executable, tuning: tuning, build: expected?.configuration.executableSHA256)
    }

    private let binding: Binding
    let metadata: BenchmarkMetadata
    private struct Route: Sendable {
        let engine: RuntimeID
        let executable: String?
        let installation: String
    }
    private let routes: [Route]
    private let localDraft: Pin?
    private var draft: Pin? { tuning.engine == .splash ? localDraft : nil }
    private var route: Route { routes.first { $0.engine == tuning.engine }! }
    var engines: [RuntimeID] { routes.map(\.engine) }
    var maximumContext: Int { min(metadata.family == "qwen35" ? 24_576 : 32_768, metadata.contextLimit ?? 32_768) }
    var requiresThinking: Bool { Self.isMuse(metadata.family) }
    var installedLoops: [ModelEnhancement.Loop] {
        [.off, .two, .three].filter { loop in loop.passes.map { LoopAdapterStore().installed($0) } ?? true }
    }

    func encode(to encoder: Encoder) throws {
        struct Listing: Encodable {
            let id, name, engine, preset, evidence: String
            let contextWindow, maxTokens: Int
            let reasoning: Bool
        }
        try Listing(id: id, name: name, engine: engine, preset: presetName, evidence: evidence(thinking: tuning.thinking),
                    contextWindow: contextWindow, maxTokens: maxTokens, reasoning: reasoning).encode(to: encoder)
    }

    func evidence(thinking: BenchmarkSuite.Thinking) -> String {
        guard let c = expected?.configuration else {
            if choice.preset == .custom { return "Custom settings · not benchmark verified" }
            return choice.preset == .memory ? "Reduced context · no qualifying coding benchmark" : "Default profile · no qualifying coding benchmark"
        }
        if c.context == tuning.context && c.settings?.maxTokens == maxTokens && c.settings?.thinking == thinking {
            return "Verified coding benchmark · exact settings"
        }
        return "Adapted from coding benchmark · \(c.context) context, \(c.settings?.maxTokens ?? 0) output, reasoning \(c.settings?.thinking.rawValue ?? "off")"
    }

    func defaults(for engine: RuntimeID) -> AgentTuning {
        var value = AgentTuning(engine: engine, context: maximumContext)
        if engine == .splash { value.memory = .streamed; value.speculation = .dflash2 }
        if reasoning { value.thinking = .low }
        return value
    }

    func applying(_ newChoice: AgentChoice) throws -> Self {
        var copy = self
        copy.choice = newChoice
        var value = defaults(for: routes[0].engine)
        if newChoice.preset == .custom {
            guard let custom = newChoice.custom, engines.contains(custom.engine),
                  (2048...maximumContext).contains(custom.context), custom.memory.supports(custom.engine),
                  custom.memory != .mapped || (metadata.embeddingTableBytes ?? 0) > 1 << 30,
                  custom.memory != .streamed || (BenchmarkMemoryPlan.expertRange.contains(custom.expertMiB) &&
                      UInt64(custom.expertMiB) << 20 < (metadata.routedExpertBytes ?? 0)),
                  custom.doryLoops.map({ metadata.family == "dory2" && (1...4).contains($0) }) ?? true,
                  reasoning || custom.thinking == .off, !requiresThinking || custom.thinking != .off else {
                throw RuntimeError("The saved custom settings aren’t supported by this checkpoint or engine.")
            }
            if metadata.isQwen4GGUF {
                let enhancement = ModelEnhancement(loop: custom.loop, speculation: custom.speculation, kv: custom.kv,
                    adapterSHA256: try custom.loop.passes.map { try LoopAdapterStore.digest($0) })
                try enhancement.validateEngine(custom.engine)
                guard (custom.speculation != .mtp || metadata.hasNextTokenHead == true),
                      custom.loop == .off || installedLoops.contains(custom.loop) else {
                    throw RuntimeError("The selected prediction head or loop adapter is unavailable.")
                }
            } else if custom.loop != .off || custom.kv != .auto || custom.speculation != .off || custom.memory != .standard {
                throw RuntimeError("This checkpoint does not support Qwen4 enhancements.")
            }
            value = custom
        } else if let c = copy.expected?.configuration, let settings = c.settings {
            value = defaults(for: c.engine)
            value.thinking = settings.thinking
            value.memory = c.memoryMode
            value.expertMiB = c.expertCacheMiB ?? BenchmarkMemoryPlan.defaultExpertMiB
            value.doryLoops = c.loopOverride
            if let enhancement = settings.enhancement {
                value.kv = enhancement.kv
                value.loop = enhancement.loop
                value.speculation = enhancement.speculation
            }
        } else if newChoice.preset == .memory {
            value.context = min(value.context, 16_384)
        } else if newChoice.preset == .quality {
            throw RuntimeError("Best Quality needs a passing coding benchmark for this checkpoint.")
        }
        if reasoning, let thinking = newChoice.thinking, !requiresThinking || thinking != .off {
            value.thinking = thinking
        }
        copy.tuning = value
        return copy
    }

    static func discover() async throws -> [AgentModel] {
        let choices = try AgentChoice.read()
        let ranking = try await AgentRanking.discover()
        let installations = BenchmarkServer.installations()
        let types = textModelTypes(installations)
        let library = LibraryScanner.scan { type, vision in
            !vision && type.map(types.contains) == true ? "mlx_lm.server" : nil
        }
        let localDraft = try discoverDraft()
        var launchers: [String: BenchmarkServer.Launcher] = [:]
        var unavailable = Set<String>()
        var result: [AgentModel] = []

        for model in library.models {
            for instance in model.instances {
                try Task.checkCancellation()
                guard let locator = locator(instance) else { continue }
                do {
                    let selection = try BenchmarkModel.select(locator)
                    let metadata = try BenchmarkInspector.inspect(url: selection.source, displayName: model.name)
                    guard metadata.architecture != .unknown, isText(metadata.family),
                          !model.name.lowercased().contains("dflash") else { continue }
                    if selection.directory {
                        guard instance.backend == .mlx, types.contains(metadata.family),
                              causalSnapshot(selection.source) else { continue }
                    }
                    let canSplash = metadata.isQwen4GGUF && localDraft != nil
                    var routes: [Route] = []
                    let engines: [RuntimeID] = selection.directory ? [.mlx] : (canSplash ? [.splash, .llamaCPP] : [.llamaCPP])
                    for engine in engines {
                        let key = engine.rawValue + "|" + (metadata.family == "dory2" ? "dory" : "standard")
                        if unavailable.contains(key) { continue }
                        if launchers[key] == nil {
                            do {
                                launchers[key] = try await BenchmarkServer.resolve(engine, family: metadata.family, installations: installations)
                            } catch is CancellationError { throw CancellationError() }
                            catch { unavailable.insert(key); continue }
                        }
                        guard let launcher = launchers[key] else { continue }
                        if engine == .splash {
                            guard let version = launcher.version, !EngineScanner.isNewer("1.9.3", than: version),
                                  (metadata.routedExpertBytes ?? 0) > UInt64(BenchmarkMemoryPlan.defaultExpertMiB) << 20 else { continue }
                        }
                        if engine == .llamaCPP && metadata.family == "dory2" && launcher.llamaBuild != .dory { continue }
                        if let root = launcher.splashRoot, engine == .splash {
                            routes.append(Route(engine: engine, executable: nil, installation: root))
                        } else if engine == .mlx {
                            guard let installed = installations.first(where: {
                                $0.engine == .mlx && $0.executable.map {
                                    URL(fileURLWithPath: $0).deletingLastPathComponent().appendingPathComponent("python") == launcher.binary
                                } == true
                            }), let executable = installed.executable else { continue }
                            routes.append(Route(engine: engine, executable: executable, installation: installed.path))
                        } else if engine == .llamaCPP {
                            routes.append(Route(engine: engine, executable: launcher.binary.path,
                                                installation: launcher.binary.deletingLastPathComponent().path))
                        }
                    }
                    guard let first = routes.first, (metadata.contextLimit ?? 32768) >= 2048 else { continue }
                    var winners: [AgentPreset: BenchmarkRecommendation.Option] = [:]
                    for preset in [AgentPreset.performance, .memory, .quality] {
                        if let option = ranking.winner(source: selection.source, preset: preset),
                           routes.contains(where: { $0.engine == option.configuration.engine }),
                           option.configuration.variant == metadata.variant {
                            winners[preset] = option
                        }
                    }
                    let alias = alias(instance, label: model.name)
                    let origin = instance.repo?.split(separator: "/").first.map(String.init) ?? instance.place
                    let entry = Self(key: alias, label: model.name.components(separatedBy: "/").last! + " · " + origin,
                                       tuning: AgentTuning(engine: first.engine, context: 2048), choice: AgentChoice(), winners: winners,
                                       reasoning: BenchmarkSuite.isQwen4(metadata.family) || metadata.family.lowercased().hasPrefix("qwen3") || isMuse(metadata.family),
                                       libraryKey: model.key,
                                       binding: Binding(backend: instance.backend.rawValue, ref: instance.ref, assembly: instance.assembly,
                                                        pin: try Pin(locator: locator, selection: selection)),
                                       metadata: metadata, routes: routes, localDraft: localDraft)
                    // A removed runtime or adapter must not hide a checkpoint from the editor.
                    if let choice = choices[alias], let configured = try? entry.applying(choice) {
                        result.append(configured)
                    } else { result.append(try entry.applying(AgentChoice())) }
                } catch is CancellationError { throw CancellationError() }
                catch { continue } // An incomplete cache entry must not hide the rest of the library.
            }
        }
        return result.sorted {
            if $0.metadata.variant.preferred != $1.metadata.variant.preferred { return $0.metadata.variant.preferred }
            return $0.key < $1.key
        }
    }

    func plan(thinking: BenchmarkSuite.Thinking = .off) throws -> BenchmarkCommand.Plan {
        let runtime = tuning.engine, installation = route.installation, executable = route.executable
        let installations = BenchmarkServer.installations()
        guard installations.contains(where: {
            $0.engine == runtime && (runtime == .splash ? $0.path == installation : $0.executable == executable)
        }) else { throw RuntimeError("The agent runtime changed. Refresh the local model catalog.") }
        let types = Self.textModelTypes(installations)
        let library = LibraryScanner.scan { type, vision in
            !vision && type.map(types.contains) == true ? "mlx_lm.server" : nil
        }
        guard library.instances.contains(where: {
            $0.backend.rawValue == binding.backend && $0.ref == binding.ref && $0.assembly == binding.assembly
                && Self.locator($0) == binding.pin.locator
        }) else { throw RuntimeError("The selected local model reference changed. Refresh the local model catalog.") }
        let selected = try binding.pin.checked()
        guard try BenchmarkInspector.inspect(url: selected.source, displayName: selected.label).family == metadata.family else {
            throw RuntimeError("The selected local model changed. Refresh the local model catalog.")
        }
        let effort: BenchmarkSuite.Thinking
        let track: BenchmarkTrack
        if Self.isMuse(metadata.family) {
            effort = thinking == .off ? .low : thinking
            track = .quality
        } else {
            // Qwen3-family models use enable_thinking in chat_template_kwargs, not launch-time effort.
            effort = BenchmarkSuite.isQwen4(metadata.family) ? thinking : .off
            track = .quick
        }
        var args = [runtime.rawValue, binding.pin.locator, "--rounds", "1", "--context", String(contextWindow),
                    "--max-tokens", String(maxTokens), "--thinking", effort.rawValue, "--suite", track.rawValue,
                    "--memory", tuning.memory.rawValue]
        if let executable { args += ["--executable", executable] }
        if let draft {
            _ = try draft.checked()
            try ModelEnhancement.validateDraft(draft.source)
            args += ["--draft", draft.locator]
            if tuning.memory == .streamed { args += ["--expert-cache-mib", String(tuning.expertMiB)] }
        }
        if let passes = tuning.doryLoops { args += ["--loops", String(passes)] }
        if metadata.isQwen4GGUF && (expected == nil || expected?.configuration.settings?.enhancement != nil) {
            args += ["--qwen-loop", tuning.loop.rawValue, "--speculation", tuning.speculation.rawValue, "--kv-format", tuning.kv.rawValue]
        }
        let plan = try BenchmarkCommand.Plan(args, agent: true)
        guard plan.model.source == selected.source, plan.model.expectedSHA == selected.expectedSHA,
              plan.draft?.source == draft?.source else {
            throw RuntimeError("The selected local model changed while preparing the agent plan.")
        }
        try plan.settings.validate(engine: runtime, family: metadata.family, context: contextWindow, track: track)
        return plan
    }

    private struct Binding: Sendable {
        let backend: String
        let ref: String
        let assembly: String?
        let pin: Pin
    }

    private struct Pin: Sendable {
        let locator: String
        let source: URL
        let expectedSHA: String?
        let directory: Bool
        let fingerprint: String

        init(locator: String, selection: BenchmarkModel) throws {
            self.locator = locator
            source = selection.source
            expectedSHA = selection.expectedSHA
            directory = selection.directory
            fingerprint = try Self.fingerprint(selection)
        }

        func checked() throws -> BenchmarkModel {
            let selection = try BenchmarkModel.select(locator)
            guard selection.source == source, selection.expectedSHA == expectedSHA, selection.directory == directory,
                  try Self.fingerprint(selection) == fingerprint else {
                throw RuntimeError("The pinned local checkpoint changed. Refresh the local model catalog.")
            }
            return selection
        }

        private static func fingerprint(_ model: BenchmarkModel) throws -> String {
            if model.directory { return try model.directoryDigest(stamp) }
            return try stamp(model.source)
        }

        private static func stamp(_ file: URL) throws -> String {
            let resolved = file.resolvingSymlinksInPath()
            var info = stat()
            guard lstat(resolved.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                throw RuntimeError("The pinned checkpoint has a missing or nonregular file.")
            }
            let identity = "\(resolved.path)|\(info.st_dev)|\(info.st_ino)|\(info.st_size)|\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec)|\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec)"
            return BenchmarkModel.hex(SHA256.hash(data: Data(identity.utf8)))
        }
    }

    private static func locator(_ instance: LibraryInstance) -> String? {
        switch instance.backend {
        case .ollama: return instance.ref
        case .hf, .splash: return instance.ggufPath
        case .mlx: return instance.server == "mlx_lm.server" ? instance.ref : nil
        }
    }

    private static func isText(_ family: String) -> Bool {
        !["embed", "bert", "clip", "t5", "audio", "tts", "draft"].contains { family.lowercased().contains($0) }
    }

    private static func isMuse(_ family: String) -> Bool { ["muse-glimmer", "muse_glimmer"].contains(family.lowercased()) }

    private static func causalSnapshot(_ source: URL) -> Bool {
        guard let config = LibraryScanner.readJSON(source.appendingPathComponent("config.json").path),
              config["dflash_config"] == nil, config["vision_config"] == nil,
              let architectures = config["architectures"] as? [String] else { return false }
        return architectures.contains { $0.hasSuffix("ForCausalLM") }
    }

    private static func textModelTypes(_ installations: [RuntimeInstallation]) -> Set<String> {
        guard let executable = installations.first(where: { $0.engine == .mlx && $0.executable?.hasSuffix("/mlx_lm.server") == true })?.executable else { return [] }
        return AppDelegate.installedMlxTypes((executable as NSString).deletingLastPathComponent).lm
    }

    private static func discoverDraft() throws -> Pin? {
        let fm = FileManager.default
        let hub = URL(fileURLWithPath: AppDelegate.hfHubDir)
        let repos = (try? fm.contentsOfDirectory(at: hub, includingPropertiesForKeys: nil)) ?? []
        for repo in repos.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where repo.lastPathComponent.hasPrefix("models--") && repo.lastPathComponent.lowercased().contains("dflash") {
            let snapshots = (try? fm.contentsOfDirectory(at: repo.appendingPathComponent("snapshots"), includingPropertiesForKeys: nil)) ?? []
            for snapshot in snapshots.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                try Task.checkCancellation()
                do {
                    try ModelEnhancement.validateDraft(snapshot)
                    _ = try BenchmarkCommand.draftSize(snapshot)
                    return try Pin(locator: snapshot.path, selection: BenchmarkModel.select(snapshot.path))
                } catch is CancellationError { throw CancellationError() }
                catch { continue }
            }
        }
        return nil
    }

    // Include a stable suffix even when there is currently only one quantization:
    // installing a second copy must never redirect an existing agent session.
    private static func alias(_ instance: LibraryInstance, label: String) -> String {
        let stem = label.lowercased().replacingOccurrences(of: "-gguf", with: "")
        let words = stem.split { !$0.isASCII || (!$0.isLetter && !$0.isNumber) }
        let readable = words.joined(separator: "-").prefix(54)
        let digest = BenchmarkModel.hex(SHA256.hash(data: Data(instance.id.utf8))).prefix(8)
        return "\(readable)-\(digest)"
    }
}

import CryptoKit
import Darwin
import Foundation

/// Public aliases are selections from the local inventory, never paths accepted from a client.
struct AgentModel: Encodable, Sendable {
    let id: String
    let name: String
    let contextWindow: Int
    let maxTokens: Int
    let reasoning: Bool
    let engine: String
    let libraryKey: String

    // A replacement under the same tag must not reuse the previous resident.
    var launchIdentity: [String] {
        [binding.pin.fingerprint, draft?.fingerprint ?? "", engine, installation, executable ?? ""]
    }

    private let binding: Binding
    private let metadata: BenchmarkMetadata
    private let draft: Pin?
    private let executable: String?
    private let installation: String
    private let memory: BenchmarkMemoryMode

    private enum CodingKeys: String, CodingKey {
        case id, name, contextWindow, maxTokens, reasoning, engine
    }

    // Splash's minimum expert store depends on the checkpoint's tensor
    // packing. The AD Q4 layout alone requires 3,169 MiB.
    private static let expertCacheMiB = 4096

    static func discover() async throws -> [AgentModel] {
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
                    var chosen: (RuntimeID, BenchmarkServer.Launcher)?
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
                                  (metadata.routedExpertBytes ?? 0) > UInt64(expertCacheMiB) << 20 else { continue }
                        }
                        if engine == .llamaCPP && metadata.family == "dory2" && launcher.llamaBuild != .dory { continue }
                        chosen = (engine, launcher)
                        break
                    }
                    guard let (engine, launcher) = chosen else { continue }
                    let draft = engine == .splash ? localDraft : nil
                    let mode: BenchmarkMemoryMode = engine == .splash ? .streamed : .standard
                    // Stable across service restarts. Recheck actual headroom at launch.
                    let context = min(metadata.family == "qwen35" ? 24_576 : 32_768, metadata.contextLimit ?? 32_768)
                    guard context >= BenchmarkMemoryPlan.contexts.lowerBound else { continue }
                    let output = min(2048, context - 1536)
                    let runtimeExecutable: String?
                    let runtimeInstallation: String
                    if engine == .splash {
                        runtimeExecutable = nil
                        guard let root = launcher.splashRoot else { continue }
                        runtimeInstallation = root
                    } else if engine == .mlx {
                        guard let installed = installations.first(where: {
                            $0.engine == .mlx && $0.executable.map {
                                URL(fileURLWithPath: $0).deletingLastPathComponent().appendingPathComponent("python") == launcher.binary
                            } == true
                        }), let executable = installed.executable else { continue }
                        runtimeExecutable = executable
                        runtimeInstallation = installed.path
                    } else {
                        runtimeExecutable = launcher.binary.path
                        runtimeInstallation = launcher.binary.deletingLastPathComponent().path
                    }
                    let alias = alias(instance, label: model.name)
                    let origin = instance.repo?.split(separator: "/").first.map(String.init) ?? instance.place
                    result.append(Self(id: alias, name: model.name.components(separatedBy: "/").last! + " · " + origin,
                                       contextWindow: context, maxTokens: output,
                                       reasoning: BenchmarkSuite.isQwen4(metadata.family) || metadata.family.lowercased().hasPrefix("qwen3") || isMuse(metadata.family),
                                       engine: engine.rawValue, libraryKey: model.key,
                                       binding: Binding(backend: instance.backend.rawValue, ref: instance.ref, assembly: instance.assembly,
                                                        pin: try Pin(locator: locator, selection: selection)),
                                       metadata: metadata, draft: draft, executable: runtimeExecutable,
                                       installation: runtimeInstallation, memory: mode))
                } catch is CancellationError { throw CancellationError() }
                catch { continue } // An incomplete cache entry must not hide the rest of the library.
            }
        }
        return result.sorted {
            if $0.metadata.variant.preferred != $1.metadata.variant.preferred { return $0.metadata.variant.preferred }
            return $0.id < $1.id
        }
    }

    func plan(thinking: BenchmarkSuite.Thinking = .off) throws -> BenchmarkCommand.Plan {
        guard let runtime = RuntimeID(rawValue: engine) else { throw RuntimeError("The agent runtime is unavailable.") }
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
                    "--memory", memory.rawValue]
        if let executable { args += ["--executable", executable] }
        if let draft {
            _ = try draft.checked()
            try ModelEnhancement.validateDraft(draft.source)
            args += ["--draft", draft.locator, "--expert-cache-mib", String(Self.expertCacheMiB), "--qwen-loop", "off",
                     "--speculation", "dflash2", "--kv-format", "auto"]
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

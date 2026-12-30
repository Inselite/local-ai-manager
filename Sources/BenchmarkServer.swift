import CryptoKit
import Foundation

/// The app's existing configured endpoints and launch agents never participate.
struct BenchmarkServer {
    let profile: RuntimeProfile
    let modelID: String
    let version: String?
    let child: BenchmarkChild

    static func installations() -> [RuntimeInstallation] {
        let configured = ServerFile(url: URL(fileURLWithPath: AppPaths.stateDir + "/mlx_servers.json"))
        let bin = UserDefaults.standard.string(forKey: "mlxBinDir").map(AppPaths.expand)
            ?? (try? configured.entries())?.compactMap { $0["binary"] as? String }.first.map { (AppPaths.expand($0) as NSString).deletingLastPathComponent }
        return RuntimeCatalog.discover(home: AppPaths.home, mlxBinDir: bin)
    }

    /// Resolve the actual benchmark launcher without probing a port or executing vendor code.
    struct Launcher {
        let binary: URL
        let version: String?
        var splashRoot: String?
        var llamaBuild: LlamaBuild?

        func fingerprint(_ engine: RuntimeID) throws -> String? {
            guard engine == .llamaCPP || (engine == .ollama && version == nil) else { return nil }
            if let llamaBuild { return try llamaBuild.verify(binary.deletingLastPathComponent()) }
            return try BenchmarkModel.fileDigest(binary)
        }
    }

    @MainActor static func resolve(_ engine: RuntimeID, family: String, executable: String? = nil,
                                   installations: [RuntimeInstallation]) throws -> Launcher {
        let fm = FileManager.default
        let installs = installations.filter { $0.engine == engine }
        switch engine {
        case .ollama, .llamaCPP:
            var profile = RuntimeProfile(id: "benchmark", engine: engine, endpoint: URL(string: "http://127.0.0.1")!)
            if engine == .ollama {
                let candidates = EngineScanner.ollamaApps.map { $0 + "/Contents/Resources/ollama" } + installs.compactMap(\.executable)
                profile.executable = executable ?? AppPaths.firstExecutable(candidates.filter { $0.hasSuffix("/ollama") })
            } else {
                let wanted: LlamaBuild = family == "dory2" ? .dory : .standard
                let managed = installs.first { $0.llamaBuild == wanted }
                let external = installs.first { $0.llamaBuild == nil && $0.executable?.hasSuffix("/llama-server") == true }
                profile.executable = executable ?? managed?.executable ?? external?.executable
                if profile.executable == nil { throw RuntimeError("Install the \(wanted.rawValue) llama.cpp runtime or select --executable.") }
            }
            let binary = try OwnedServers.executable(for: profile)
            let install = installs.first { $0.executable == binary.path || $0.path + "/Contents/Resources/ollama" == binary.path }
            return Launcher(binary: binary, version: install?.version, llamaBuild: install?.llamaBuild)
        case .mlx:
            let path = executable ?? installs.compactMap(\.executable).first { $0.hasSuffix("/mlx_lm.server") }
            guard let path, path.hasPrefix("/"), path.hasSuffix("/mlx_lm.server"), fm.isExecutableFile(atPath: path) else {
                throw RuntimeError("Select an installed mlx_lm.server executable.")
            }
            let binary = URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("python")
            guard OwnedServers.nativePythonInterpreter(binary.path) else { throw RuntimeError("MLX needs a native Python environment.") }
            return Launcher(binary: binary, version: installs.first { $0.executable == path }?.version)
        case .rapidMLX:
            let path = executable ?? installs.compactMap(\.executable).first { $0.hasSuffix("/rapid-mlx") }
            let profile = RuntimeProfile(id: "benchmark", engine: engine, endpoint: URL(string: "http://127.0.0.1")!, executable: path)
            let binary = try OwnedServers.executable(for: profile)
            guard let version = installs.first(where: { $0.executable == binary.path })?.version,
                  !EngineScanner.isNewer("1.2.5", than: version) else {
                throw RuntimeError("Select the detected Rapid-MLX 1.2.5 or later installation.")
            }
            return Launcher(binary: binary, version: version)
        case .splash:
            guard let installation = installs.first(where: { fm.fileExists(atPath: $0.path + "/release.json") }),
                  fm.isReadableFile(atPath: installation.path + "/install/launcher.py") else {
                throw RuntimeError("Splash needs an installed packaged release.")
            }
            let binary = URL(fileURLWithPath: installation.path + "/python/bin/python3")
            guard OwnedServers.nativePythonInterpreter(binary.path) else { throw RuntimeError("Invalid packaged Splash interpreter.") }
            return Launcher(binary: binary, version: installation.version, splashRoot: installation.path)
        default: throw RuntimeError("No isolated benchmark launcher for this engine.")
        }
    }

    @MainActor static func launch(engine: RuntimeID, launcher: Launcher, home: URL, model: URL, digest: String,
                                  metadata: BenchmarkMetadata, context: Int, draft: URL?,
                                  admission: BenchmarkMemoryPlan.Admission, loopOverride: Int?, extraArguments: [String]) throws -> Self {
        let fm = FileManager.default
        let port = try freePort()
        let alias = "bench-" + UUID().uuidString.lowercased()
        let endpoint = URL(string: "http://127.0.0.1:\(port)")!
        let binding = ["--host", "127.0.0.1", "--port", String(port)]
        let profile = RuntimeProfile(id: alias, engine: engine, endpoint: endpoint, model: model.path, context: context)
        var env = ["HOME": home.path, "CFFIXED_USER_HOME": home.path, "TMPDIR": home.path,
                   "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8", "HF_HOME": home.path + "/hf",
                   "HF_HUB_OFFLINE": "1", "TRANSFORMERS_OFFLINE": "1", "PYTHONDONTWRITEBYTECODE": "1",
                   "PYTHONNOUSERSITE": "1", "HF_HUB_DISABLE_TELEMETRY": "1", "DO_NOT_TRACK": "1"]
        let modelID: String
        let arguments: [String]
        switch engine {
        case .ollama:
            modelID = alias + ":" + tag
            let store = home.appendingPathComponent("store")
            try makeStore(store, alias: alias, model: model, digest: digest, metadata: metadata)
            env["OLLAMA_HOST"] = "127.0.0.1:\(port)"
            env["OLLAMA_MODELS"] = store.path
            env["OLLAMA_NO_CLOUD"] = "1"
            env["OLLAMA_NOPRUNE"] = "1"
            env["OLLAMA_NUM_PARALLEL"] = "1"
            env["OLLAMA_CONTEXT_LENGTH"] = String(context)
            env["OLLAMA_MAX_LOADED_MODELS"] = "1"
            arguments = ["serve"]
        case .llamaCPP:
            modelID = alias
            var args = try OwnedServers.arguments(for: profile) + ["--alias", alias, "--parallel", "1", "--no-webui"]
            if let loops = loopOverride {
                guard metadata.family == "dory2", metadata.loops == loops else { throw RuntimeError("Mismatched loop budget.") }
                args += ["--override-kv", "dory2.num_loops=int:\(loops),dory2.recurrent_kv_cache_mode=str:per_loop"]
            }
            arguments = args
        case .mlx:
            try fm.createDirectory(at: home.appendingPathComponent("hf/hub"), withIntermediateDirectories: true)
            modelID = "default_model"
            arguments = ["-I", "-B", "-m", "mlx_lm.server", "--model", model.path, "--allowed-origins", "null.invalid"] + binding
        case .rapidMLX:
            modelID = alias
            env["RAPID_MLX_DISABLE_VERSION_CHECK"] = "1"
            env["RAPID_MLX_TELEMETRY"] = "0"
            env["RAPID_MLX_DEPENDENCY_REPAIR_RETRIED"] = "1"
            arguments = ["--no-telemetry", "--disable-version-check", "serve", model.path, "--served-model-name", alias,
                         "--disable-model-downloads", "--disable-disk-caches", "--max-concurrent-requests", "1"] + binding
        case .splash:
            guard let draft, let root = launcher.splashRoot else { throw RuntimeError("Splash requires a packaged release and a draft.") }
            // Even with --model-dir, packaged Splash requires an owner/repo API identity.
            modelID = "local/" + alias
            arguments = ["-I", "-B", root + "/install/launcher.py", "serve", "--offline", "--language-only",
                         "--model", modelID, "--model-dir", model.path, "--draft-model", draft.path,
                         "--max-context", String(context), "--max-concurrent-requests", "1", "--disable-ane", "--no-webui"] + binding
        default: throw RuntimeError("No isolated benchmark launcher for this engine.")
        }
        try Task.checkCancellation()
        let child = try BenchmarkChild(binary: launcher.binary, arguments: arguments + admission.arguments + extraArguments, environment: env, home: home)
        return Self(profile: profile, modelID: modelID, version: launcher.version, child: child)
    }

    @MainActor private static func freePort() throws -> Int {
        for _ in 0..<20 {
            let port = Int.random(in: 49152...65535)
            if OwnedServers.portIsFree(port) { return port }
        }
        throw RuntimeError("No free benchmark port.")
    }

    // Ollama strips the reserved :local selector when resolving generation requests.
    private static let tag = "benchmark"

    /// Build a minimal text-only manifest. Never inherit an adapter, parameters,
    /// projector, template or a remote reference from an existing installation.
    private static func makeStore(_ store: URL, alias: String, model: URL, digest: String, metadata: BenchmarkMetadata) throws {
        let fm = FileManager.default
        let blobs = store.appendingPathComponent("blobs")
        let tag = store.appendingPathComponent("manifests/registry.ollama.ai/library/\(alias)/\(Self.tag)")
        try fm.createDirectory(at: blobs, withIntermediateDirectories: true)
        try fm.createDirectory(at: tag.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: model, to: blobs.appendingPathComponent("sha256-" + digest))
        let config: [String: Any] = ["model_format": "gguf", "model_family": metadata.family, "model_families": [metadata.family],
                                     "file_type": metadata.quantization, "architecture": "arm64", "os": "darwin",
                                     "rootfs": ["type": "layers", "diff_ids": ["sha256:" + digest]]]
        let data = try JSONSerialization.data(withJSONObject: config, options: .sortedKeys)
        let hash = BenchmarkModel.hex(SHA256.hash(data: data))
        try data.write(to: blobs.appendingPathComponent("sha256-" + hash))
        let manifest: [String: Any] = ["schemaVersion": 2, "mediaType": "application/vnd.docker.distribution.manifest.v2+json",
            "config": ["mediaType": "application/vnd.docker.container.image.v1+json", "digest": "sha256:" + hash, "size": data.count],
            "layers": [["mediaType": "application/vnd.ollama.image.model", "digest": "sha256:" + digest, "size": metadata.weightBytes]]]
        try JSONSerialization.data(withJSONObject: manifest).write(to: tag)
    }

    func waitUntilReady() async throws -> String? {
        let client = RuntimeClient()
        let deadline = ContinuousClock.now + .seconds(120)
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            guard child.running else { throw RuntimeError("The benchmark server exited before it was ready. Check model and runtime compatibility.") }
            let status = await client.observe(profile)
            if [.failed, .incompatible, .unauthorized].contains(status.health) {
                throw RuntimeError(status.message ?? "The private server didn’t return the expected protocol.")
            }
            if status.health == .ready {
                // MLX readiness already verified the requested directory, including macOS path aliases.
                guard child.running, profile.engine == .mlx || status.models.contains(modelID) else {
                    throw RuntimeError("The private server did not advertise the expected checkpoint. No prompt sent.")
                }
                if profile.engine == .ollama { return await client.ollamaVersion(profile) }
                if profile.engine == .llamaCPP { return await client.llamaBuild(profile) ?? version }
                return version
            }
            try await Task.sleep(for: .milliseconds(150))
        }
        throw RuntimeError("Private server did not become ready within 120 seconds.")
    }
}

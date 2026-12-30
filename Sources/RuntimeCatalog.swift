import Foundation

/// Capabilities describe implemented adapters, not permission to control an installation.
/// Installation discovery never runs a command, probes a port, or establishes ownership.
enum RuntimeCatalog {
    private static let monitor: Set<RuntimeAction> = [.discover, .health, .listModels]
    private static let managed: Set<RuntimeAction> = [.discover, .health, .listModels, .start, .stop]
    private static let localLMStudio: Set<RuntimeAction> = [.discover, .health, .listModels, .currentModel, .load, .unload]
    private static let builtIn: Set<RuntimeAction> = [
        .discover, .health, .listModels, .currentModel, .metrics, .start, .stop,
        .load, .unload, .download, .deleteModel, .install, .update, .uninstall,
    ]

    // The existing EngineScanner remains responsible for built-in maintenance and
    // configured checkout/environment discovery. These paths are passive inventory only.
    static let all: [RuntimeDescriptor] = [
        RuntimeDescriptor(.ollama, "Ollama", .builtIn, actions: builtIn.subtracting([.start, .stop]),
                          homepage: "https://ollama.com", executables: ["ollama"], applications: ["Ollama.app"]),
        RuntimeDescriptor(.mlx, "MLX", .builtIn, actions: builtIn,
                          homepage: "https://github.com/ml-explore/mlx-lm", executables: ["mlx_lm.server", "mlx_vlm.server"]),
        RuntimeDescriptor(.splash, "Splash", .builtIn, actions: builtIn,
                          homepage: "https://github.com/incoai/splash", executables: ["splash"]),
        RuntimeDescriptor(.splish, "Splish", .builtIn, actions: builtIn,
                          homepage: "https://github.com/publicExcess/splish", executables: ["splish"]),
        RuntimeDescriptor(.basalt, "Basalt", .managed, minimumMacOS: 27,
                          actions: managed.union([.currentModel, .load]),
                          homepage: "https://github.com/goodmai/basalt", executables: ["basalt", "Basalt"]),
        RuntimeDescriptor(.strata, "Strata", .monitored, actions: monitor.union([.currentModel]),
                          homepage: "https://github.com/Niko1221/Strata", executables: ["strata"], applications: ["Strata.app"]),
        RuntimeDescriptor(.llamaCPP, "llama.cpp", .managed, actions: managed,
                          homepage: "https://github.com/ggml-org/llama.cpp", executables: ["llama-server", "llama-cli"]),
        RuntimeDescriptor(.lmStudio, "LM Studio", .monitored, actions: localLMStudio,
                          homepage: "https://lmstudio.ai", executables: ["lms"], applications: ["LM Studio.app"]),
        RuntimeDescriptor(.llmster, "llmster", .monitored, actions: localLMStudio,
                          homepage: "https://lmstudio.ai/docs/developer/core/headless", executables: ["llmster"]),
        RuntimeDescriptor(.omlx, "oMLX", .managed, actions: managed,
                          homepage: "https://github.com/jundot/omlx", executables: ["omlx"], applications: ["oMLX.app"]),
        RuntimeDescriptor(.openAI, "OpenAI-compatible endpoint", .monitored, actions: [.health, .listModels],
                          homepage: "https://platform.openai.com/docs/api-reference/models/list"),
        RuntimeDescriptor(.ds4, "DwarfStar (DS4)", .managed, actions: managed,
                          homepage: "https://github.com/antirez/ds4", executables: ["ds4-server", "ds4"]),
        RuntimeDescriptor(.uzu, "uzu / Mirai", .monitored, minimumMacOS: 27, actions: monitor,
                          homepage: "https://github.com/trymirai/uzu", executables: ["uzu", "mirai"], applications: ["Uzu.app", "Mirai.app"]),
        RuntimeDescriptor(.mtplx, "MTPLX", .monitored, actions: monitor,
                          homepage: "https://github.com/youssofal/MTPLX", executables: ["mtplx"], applications: ["MTPLX.app"]),
        RuntimeDescriptor(.tensorFold, "TensorFold", .monitored, actions: monitor,
                          homepage: "https://github.com/ashhart/TensorFold", executables: ["tensorfold", "tensorfold-native"], applications: ["TensorFold.app"]),
        RuntimeDescriptor(.kapitsa, "Kapitsa", .monitored, actions: monitor,
                          homepage: "https://github.com/nace-ai/kapitsa", executables: ["kapitsa"]),
        RuntimeDescriptor(.rapidMLX, "Rapid-MLX", .managed, actions: managed,
                          homepage: "https://github.com/raullenchai/Rapid-MLX", executables: ["rapid-mlx"], applications: ["Rapid-MLX.app"]),
        RuntimeDescriptor(.genie, "Genie", .managed, actions: managed,
                          homepage: "https://github.com/gpustack/genie", executables: ["genie"]),
        RuntimeDescriptor(.mlxServe, "MLX-Serve", .managed, actions: managed,
                          homepage: "https://github.com/ddalcu/mlx-serve", executables: ["mlx-serve"], applications: ["MLX-Serve.app"]),
        RuntimeDescriptor(.oxil, "OXIL", .monitored, actions: monitor,
                          homepage: "https://github.com/zach0028/oxil", executables: ["oxil", "oxil-server"]),
        RuntimeDescriptor(.streamlx, "streamlx", .monitored, actions: monitor,
                          homepage: "https://github.com/srcterm/streamlx", executables: ["streamlx"]),
        RuntimeDescriptor(.exo, "exo", .monitored, actions: monitor,
                          homepage: "https://github.com/exo-explore/exo", executables: ["exo"], applications: ["EXO.app"]),
        // vllm alone is NOT evidence of the Metal plugin; see distribution discovery.
        RuntimeDescriptor(.vllmMetal, "vLLM-Metal", .monitored, actions: monitor,
                          homepage: "https://github.com/vllm-project/vllm-metal"),
        RuntimeDescriptor(.vllmMLX, "vLLM-MLX", .monitored, actions: monitor,
                          homepage: "https://github.com/waybarrios/vllm-mlx", executables: ["vllm-mlx"]),
        RuntimeDescriptor(.sglang, "SGLang", .monitored, actions: monitor,
                          homepage: "https://github.com/sgl-project/sglang", executables: ["sglang"]),
        RuntimeDescriptor(.mistralRS, "mistral.rs", .monitored, actions: monitor,
                          homepage: "https://github.com/EricLBuehler/mistral.rs", executables: ["mistralrs", "mistralrs-server"]),
        // A docker executable does not prove that the model plugin is installed.
        RuntimeDescriptor(.dockerModelRunner, "Docker Model Runner", .monitored, actions: monitor,
                          homepage: "https://github.com/docker/model-runner", executables: ["docker-model", "dmr"]),
        RuntimeDescriptor(.localAI, "LocalAI", .monitored, actions: monitor,
                          homepage: "https://github.com/mudler/LocalAI", executables: ["local-ai", "localai"]),
        RuntimeDescriptor(.koboldCPP, "KoboldCpp", .monitored, actions: monitor,
                          homepage: "https://github.com/LostRuins/koboldcpp", executables: ["koboldcpp", "koboldcpp-mac-arm64"]),
        RuntimeDescriptor(.jan, "Jan", .monitored, actions: monitor,
                          homepage: "https://github.com/janhq/jan", executables: ["jan"], applications: ["Jan.app"]),
        RuntimeDescriptor(.osaurus, "Osaurus", .monitored, actions: monitor,
                          homepage: "https://github.com/osaurus-ai/osaurus", executables: ["osaurus"], applications: ["Osaurus.app"]),
        RuntimeDescriptor(.swama, "Swama", .monitored, actions: monitor,
                          homepage: "https://github.com/Trans-N-ai/swama", executables: ["swama"]),
        RuntimeDescriptor(.rmlx, "rMLX", .monitored, actions: monitor,
                          homepage: "https://github.com/Pushkinist/rMLX", executables: ["rmlx"]),
        RuntimeDescriptor(.gmlx, "gmlx", .monitored, actions: monitor,
                          homepage: "https://github.com/asher/gmlx", executables: ["gmlx"]),
        RuntimeDescriptor(.gpt4all, "GPT4All", .monitored, actions: monitor,
                          homepage: "https://github.com/nomic-ai/gpt4all", applications: ["GPT4All.app"]),
        RuntimeDescriptor(.liteRT, "LiteRT-LM", .monitored, actions: monitor,
                          homepage: "https://github.com/google-ai-edge/LiteRT-LM", executables: ["litert-lm"]),
        RuntimeDescriptor(.mlc, "MLC LLM", .monitored, actions: monitor,
                          homepage: "https://llm.mlc.ai", executables: ["mlc_llm"]),
        RuntimeDescriptor(.mlxOmni, "MLX Omni Server", .monitored, actions: monitor,
                          homepage: "https://github.com/madroidmaq/mlx-omni-server", executables: ["mlx_omni_server"]),
        RuntimeDescriptor(.mlxOpenAI, "MLX OpenAI Server", .monitored, actions: monitor,
                          homepage: "https://github.com/cubist38/mlx-openai-server", executables: ["mlx-openai-server"]),
        RuntimeDescriptor(.llamaSwap, "llama-swap", .router, actions: monitor,
                          homepage: "https://github.com/mostlygeek/llama-swap", executables: ["llama-swap"]),
        RuntimeDescriptor(.llamactl, "llamactl", .router, actions: monitor,
                          homepage: "https://github.com/lordmathis/llamactl", executables: ["llamactl"]),
    ]

    private static let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })

    static func descriptor(_ id: RuntimeID) -> RuntimeDescriptor {
        // The catalogue is exhaustive; unknown raw IDs fail RuntimeID decoding.
        byID[id]!
    }

    /// Only named products in caller-selected locations and documented user install
    /// locations are examined. Pass empty applications/bins to isolate a synthetic home.
    /// A discovered app/CLI says nothing about whether an HTTP endpoint is running.
    static func discover(home: String, applications: [String] = ["/Applications"],
                         bins: [String] = ["/opt/homebrew/bin", "/usr/local/bin"],
                         mlxBinDir: String? = nil, splishRoot: String? = nil) -> [RuntimeInstallation] {
        guard home.hasPrefix("/") else { return [] }
        return Discovery(home: home, applications: applications, bins: bins).run(mlxBinDir: mlxBinDir, splishRoot: splishRoot)
    }

    private struct PythonPackage {
        let name: String
        let version: String?
    }

    private final class Discovery {
        let home: String
        let applications: [String]
        let bins: [String]
        let fm = FileManager.default
        var packageCache: [String: [PythonPackage]] = [:]

        init(home: String, applications: [String], bins: [String]) {
            self.home = (home as NSString).standardizingPath
            self.applications = applications
            self.bins = bins
        }

        func run(mlxBinDir: String?, splishRoot: String?) -> [RuntimeInstallation] {
            let appRoots = paths(applications + [home + "/Applications"])
            let commonBins = paths(bins + [home + "/.local/bin", home + "/bin", home + "/.cargo/bin"])
            var results: [RuntimeInstallation] = []
            for descriptor in RuntimeCatalog.all {
                var found: [String: RuntimeInstallation] = [:]
                for root in appRoots {
                    for name in descriptor.applications {
                        let path = canonical(root + "/" + name)
                        guard isDirectory(path), let info = plist(path + "/Contents/Info.plist") else { continue }
                        let version = text(info["CFBundleShortVersionString"]) ?? text(info["CFBundleVersion"])
                        let binary = text(info["CFBundleExecutable"])
                        let executable = binary.flatMap { name -> String? in
                            guard !name.contains("/"), name != ".", name != ".." else { return nil }
                            let candidate = path + "/Contents/MacOS/" + name
                            return isExecutable(candidate) ? canonical(candidate) : nil
                        }
                        found[path] = RuntimeInstallation(engine: descriptor.id, path: path,
                                                          version: version, executable: executable)
                    }
                }

                let distributions = Self.pythonDistributions(descriptor.id)
                var extra = extraBins(descriptor.id, distributions: distributions)
                if descriptor.id == .mlx, let mlxBinDir { extra.append(mlxBinDir) }
                if descriptor.id == .splish, let splishRoot { extra.append(splishRoot) }
                let searchBins = commonBins + paths(extra).filter { !commonBins.contains($0) }
                for bin in searchBins {
                    for name in descriptor.executables {
                        let candidate = bin + "/" + name
                        guard isExecutable(candidate) else { continue }
                        let real = canonical(candidate)
                        // A CLI link into an already-discovered bundle is one install,
                        // not a second standalone installation of the same product.
                        if found.values.contains(where: { $0.path.hasSuffix(".app") && real.hasPrefix($0.path + "/Contents/") }) { continue }
                        if descriptor.id == .splash, let release = EngineScanner.releaseRoot(wrapper: real, home: home),
                           let metadata = json(release + "/release.json") {
                            let root = canonical(release)
                            found[root] = RuntimeInstallation(engine: .splash, path: root, version: text(metadata["version"]), executable: real)
                            continue
                        }
                        if descriptor.id == .splish {
                            let root = (real as NSString).deletingLastPathComponent
                            if fm.fileExists(atPath: root + "/install/launcher.py") {
                                found[root] = RuntimeInstallation(engine: .splish, path: root, version: checkoutRevision(root), executable: real)
                                continue
                            }
                        }
                        let prefix = ((real as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
                        let package = distributions.isEmpty ? nil : pythonPackages(prefix).first { distributions.contains($0.name) }
                        let brew = brewPackage(real)
                        let installationPath = brew?.root ?? (package == nil ? real : canonical(prefix))
                        guard found[installationPath] == nil else { continue }
                        let version = brew?.version ?? package?.version ?? npmVersion(real, engine: descriptor.id)
                            ?? localRelease(real, engine: descriptor.id)
                        found[installationPath] = RuntimeInstallation(engine: descriptor.id, path: installationPath,
                                                                      version: version, executable: real)
                    }
                    // Packages which have no dedicated CLI (notably vLLM-Metal)
                    // still have positive installation evidence in dist-info metadata.
                    guard !distributions.isEmpty else { continue }
                    let prefix = (bin as NSString).deletingLastPathComponent
                    let packages = pythonPackages(prefix)
                    guard let package = packages.first(where: { distributions.contains($0.name) }) else { continue }
                    let realPrefix = canonical(prefix)
                    guard found[realPrefix] == nil else { continue }
                    let server = descriptor.id == .vllmMetal ? bin + "/vllm" : nil
                    found[realPrefix] = RuntimeInstallation(engine: descriptor.id, path: realPrefix,
                        version: package.version, executable: server.flatMap { isExecutable($0) ? canonical($0) : nil })
                }
                if descriptor.id == .llamaCPP {
                    let state = URL(fileURLWithPath: home + "/Library/Application Support/Local AI Manager")
                    for build in LlamaBuild.allCases {
                        guard let installation = build.installation(state: state) else { continue }
                        found = found.filter { $0.value.executable != installation.executable }
                        found[installation.path] = installation
                    }
                }
                if descriptor.id == .strata {
                    let apps = found.values.filter { $0.path.hasSuffix(".app") }.map(\.path)
                    for component in strataComponents(apps: apps) {
                        if let executable = component.executable {
                            let aliases = found.filter { !$0.value.path.hasSuffix(".app") && $0.value.executable == executable }.map(\.key)
                            for alias in aliases { found.removeValue(forKey: alias) }
                        }
                        found[component.path] = component
                    }
                }
                results.append(contentsOf: found.values.sorted { $0.path < $1.path })
            }
            return results
        }

        // Read a checkout's revision without invoking git or fetching its remote.
        func checkoutRevision(_ root: String) -> String? {
            let git = root + "/.git/"
            guard let head = text(smallText(git + "HEAD")) else { return nil }
            let revision: String
            if head.hasPrefix("ref: refs/heads/") {
                let ref = String(head.dropFirst(5))
                guard !ref.contains(".."), let hash = text(smallText(git + ref)) else { return nil }
                revision = hash
            } else { revision = head }
            guard [40, 64].contains(revision.count), revision.allSatisfy(\.isHexDigit) else { return nil }
            return String(revision.prefix(7))
        }

        // Desktop, Control and Metal engine have independent release numbers.
        // Inventory them separately; neither the app version nor the active.json
        // selection is evidence of a component's own version or running state.
        func strataComponents(apps: [String]) -> [RuntimeInstallation] {
            let components = home + "/.local/share/strata/components"
            var controls = children(components + "/control").map { components + "/control/" + $0 }
            controls.append(home + "/.local/share/strata/terminal")
            var engines = children(components + "/engine").map { components + "/engine/" + $0 }
            for app in apps {
                let resources = app + "/Contents/Resources"
                controls.append(resources + "/control")
                let bundle = resources + "/engine-bundle"
                engines.append(bundle)
                engines += children(bundle).map { bundle + "/" + $0 }
                engines += children(bundle + "/engine").map { bundle + "/engine/" + $0 }
            }
            var result: [RuntimeInstallation] = []
            for root in paths(controls) {
                guard isDirectory(root + "/strata_control"), let version = smallText(root + "/VERSION").flatMap({ text($0) }) else { continue }
                let executable = root + "/bin/strata"
                result.append(RuntimeInstallation(engine: .strata, path: root, version: version,
                    executable: isExecutable(executable) ? canonical(executable) : nil))
            }
            for root in paths(engines) {
                guard let manifest = json(root + "/engine-component.json"),
                      manifest["id"] as? String == "strata-engine",
                      manifest["platform"] as? String == "macos-arm64",
                      manifest["backend"] as? String == "metal",
                      let version = text(manifest["version"]) else { continue }
                var executable: String?
                if let entry = text(manifest["entrypoint"]), !entry.hasPrefix("/") {
                    let candidate = canonical(root + "/" + entry)
                    if candidate.hasPrefix(root + "/"), isExecutable(candidate) { executable = candidate }
                }
                result.append(RuntimeInstallation(engine: .strata, path: root, version: version, executable: executable))
            }
            return result
        }

        func extraBins(_ id: RuntimeID, distributions: [String]) -> [String] {
            var paths: [String] = []
            for distribution in distributions {
                paths += [home + "/.local/share/pipx/venvs/\(distribution)/bin",
                          home + "/.local/pipx/venvs/\(distribution)/bin",
                          home + "/.local/share/uv/tools/\(distribution)/bin"]
            }
            if !distributions.isEmpty {
                paths += [home + "/.venv/bin", home + "/.venv-\(id.rawValue)/bin"]
            }
            switch id {
            case .mlx:
                paths += [home + "/.venv-mlx/bin", home + "/mlx/bin"]
            case .splish:
                paths.append(home + "/splish")
            case .rapidMLX:
                paths.append(home + "/.rapid-mlx/bin")
            case .lmStudio, .llmster:
                paths += [home + "/.lmstudio/bin", home + "/.cache/lm-studio/bin"]
                if id == .llmster { paths += llmsterBins() }
            case .dockerModelRunner:
                paths += [home + "/.docker/cli-plugins"]
                for root in self.paths(applications + [home + "/Applications"]) {
                    paths.append(root + "/Docker.app/Contents/Resources/cli-plugins")
                }
                for bin in self.paths(bins) {
                    paths.append((bin as NSString).deletingLastPathComponent + "/lib/docker/cli-plugins")
                }
            default: break
            }
            return paths
        }

        // The installer keeps llmster releases beside each other, not in the
        // shared lms client directory. Do not mistake lms alone for the daemon.
        func llmsterBins() -> [String] {
            var result: [String] = []
            for base in [home + "/.lmstudio", home + "/.cache/lm-studio"] {
                let releases = base + "/llmster"
                for version in children(releases) where version.first?.isNumber == true {
                    result.append(releases + "/" + version)
                }
            }
            return result
        }

        static func pythonDistributions(_ id: RuntimeID) -> [String] {
            switch id {
            case .mlx: return ["mlx-lm", "mlx-vlm"]
            case .omlx: return ["omlx"]
            case .mtplx: return ["mtplx"]
            case .rapidMLX: return ["rapid-mlx"]
            case .streamlx: return ["streamlx"]
            case .exo: return ["exo"]
            case .vllmMetal: return ["vllm-metal"]
            case .vllmMLX: return ["vllm-mlx"]
            case .sglang: return ["sglang"]
            case .mlxOmni, .mlxOpenAI, .liteRT: return [id.rawValue]
            case .mlc: return ["mlc-llm", "mlc-llm-nightly"]
            default: return []
            }
        }

        private static let recognizedDistributions: Set<String> = Set(RuntimeID.allCases.flatMap { pythonDistributions($0) })

        func pythonPackages(_ prefix: String) -> [PythonPackage] {
            let root = canonical(prefix)
            if let cached = packageCache[root] { return cached }
            var packages: [PythonPackage] = []
            // Exactly two bounded package layouts, never a recursive home/library scan.
            for lib in [root + "/lib", root + "/lib64"] {
                for python in children(lib) where python.hasPrefix("python3.") {
                    let site = lib + "/" + python + "/site-packages"
                    for name in children(site) where name.hasSuffix(".dist-info") {
                        let stem = name.dropLast(".dist-info".count)
                        guard let dash = stem.lastIndex(of: "-"),
                              Self.recognizedDistributions.contains(normalized(String(stem[..<dash]))) else { continue }
                        guard let metadata = smallText(site + "/" + name + "/METADATA") else { continue }
                        var packageName: String?
                        var version: String?
                        for line in metadata.split(whereSeparator: \.isNewline) {
                            if line.hasPrefix("Name: ") { packageName = normalized(String(line.dropFirst(6))) }
                            if line.hasPrefix("Version: ") { version = text(String(line.dropFirst(9))) }
                            if packageName != nil && version != nil { break }
                        }
                        if let packageName { packages.append(PythonPackage(name: packageName, version: version)) }
                    }
                }
            }
            packageCache[root] = packages
            return packages
        }

        func brewPackage(_ executable: String) -> (root: String, version: String)? {
            let parts = executable.split(separator: "/")
            guard let index = parts.firstIndex(of: "Cellar"), parts.count > index + 3 else { return nil }
            let prefix = "/" + parts[...(index + 2)].joined(separator: "/")
            // A Cellar-shaped pathname alone isn't package metadata.
            guard json(prefix + "/INSTALL_RECEIPT.json") != nil else { return nil }
            guard let version = text(String(parts[index + 2])) else { return nil }
            return (prefix, version)
        }

        // Portable CLI bundles have no Info.plist. Read their release receipt
        // only in the per-user, versioned layout, never by executing a binary.
        func localRelease(_ executable: String, engine: RuntimeID) -> String? {
            guard [.basalt, .mlxServe, .genie].contains(engine) else { return nil }
            let root = (executable as NSString).deletingLastPathComponent
            let version = (root as NSString).lastPathComponent
            guard executable == "\(home)/.local/share/local-ai-manager/engines/\(engine.rawValue)/\(version)/\(engine.rawValue)",
                  let record = json(root + "/release.json"), record["engine"] as? String == engine.rawValue,
                  record["version"] as? String == version else { return nil }
            return version
        }

        func npmVersion(_ executable: String, engine: RuntimeID) -> String? {
            guard engine == .genie else { return nil }
            var directory = (executable as NSString).deletingLastPathComponent
            for _ in 0..<4 {
                if let package = json(directory + "/package.json"),
                   package["name"] as? String == "@gpustack/genie" {
                    return text(package["version"])
                }
                directory = (directory as NSString).deletingLastPathComponent
            }
            return nil
        }

        func paths(_ input: [String]) -> [String] {
            var seen = Set<String>()
            return input.compactMap { input in
                let expanded = input == "~" ? home : input.hasPrefix("~/") ? home + input.dropFirst() : input
                guard expanded.hasPrefix("/") else { return nil }
                let path = canonical(expanded)
                return seen.insert(path).inserted ? path : nil
            }
        }

        func canonical(_ path: String) -> String {
            ((path as NSString).standardizingPath as NSString).resolvingSymlinksInPath
        }

        func isDirectory(_ path: String) -> Bool {
            var directory: ObjCBool = false
            return fm.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
        }

        func isExecutable(_ path: String) -> Bool {
            guard fm.isExecutableFile(atPath: path),
                  let attributes = try? fm.attributesOfItem(atPath: canonical(path)) else { return false }
            return attributes[.type] as? FileAttributeType == .typeRegular
        }

        func children(_ path: String) -> [String] {
            (try? fm.contentsOfDirectory(atPath: path).sorted()) ?? []
        }

        func smallData(_ path: String) -> Data? {
            guard let attributes = try? fm.attributesOfItem(atPath: path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = attributes[.size] as? NSNumber, size.intValue <= 1_048_576 else { return nil }
            return try? Data(contentsOf: URL(fileURLWithPath: path))
        }

        func smallText(_ path: String) -> String? {
            smallData(path).flatMap { String(data: $0, encoding: .utf8) }
        }

        func plist(_ path: String) -> [String: Any]? {
            guard let data = smallData(path) else { return nil }
            return (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any]
        }

        func json(_ path: String) -> [String: Any]? {
            guard let data = smallData(path) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }

        func text(_ value: Any?) -> String? {
            guard let value = value as? String else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }

        func normalized(_ name: String) -> String {
            name.lowercased().replacingOccurrences(of: "_", with: "-").replacingOccurrences(of: ".", with: "-")
        }
    }
}

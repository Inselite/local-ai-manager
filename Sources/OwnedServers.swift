import Foundation
import Darwin

/// Foreground children created by this instance only; endpoints and remembered PIDs confer no ownership.
@MainActor
final class OwnedServers {
    private struct Child {
        let process: Process
        let identity: UUID
        let port: Int
        var stopping = false
    }

    private var children: [String: Child] = [:]
    private static let nativeHeaders: Set<Data> = [
        Data([0xcf, 0xfa, 0xed, 0xfe]), Data([0xfe, 0xed, 0xfa, 0xcf]),
        Data([0xce, 0xfa, 0xed, 0xfe]), Data([0xfe, 0xed, 0xfa, 0xce]),
        Data([0xca, 0xfe, 0xba, 0xbe]), Data([0xbe, 0xba, 0xfe, 0xca]),
        Data([0xca, 0xfe, 0xba, 0xbf]), Data([0xbf, 0xba, 0xfe, 0xca])
    ]
    var onExit: ((String, Int, Int32) -> Void)?

    init() {}

    func start(_ profile: RuntimeProfile) throws -> Int {
        guard children[profile.id] == nil else {
            throw RuntimeError("This profile already has an owned process; wait for its exit before restarting.")
        }
        let arguments = try Self.arguments(for: profile)
        if profile.engine == .basalt,
           ProcessInfo.processInfo.operatingSystemVersion.majorVersion < 27 {
            throw RuntimeError("goodmai/Basalt requires macOS 27 or later.")
        }
        let executable = try Self.executable(for: profile)
        guard !children.values.contains(where: { $0.port == profile.port }),
              Self.portIsFree(profile.port) else {
            throw RuntimeError("Port \(profile.port) is already in use or cannot be bound.")
        }

        let root = Self.stateDirectory(for: profile)
        let home = root.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        // DS4 locates its Metal kernels relative to its distribution directory.
        process.currentDirectoryURL = executable.deletingLastPathComponent()
        // Do not inherit credentials, Python injection hooks, engine flags, cloud settings,
        // or an engine's existing user configuration. Python console entrypoints use their own venv.
        process.environment = [
            "HOME": home.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "LANG": "en_US.UTF-8",
            "PYTHONNOUSERSITE": "1",
            "HF_HUB_OFFLINE": "1",
            "TRANSFORMERS_OFFLINE": "1",
            "HF_HUB_DISABLE_TELEMETRY": "1",
            "DO_NOT_TRACK": "1",
            "BASALT_NO_UPDATE_CHECK": "1",
            "BASALT_NO_AUTO_UPDATE": "1",
            "GENIE_NO_SHELL_COMPLETION": "1",
            "RAPID_MLX_DISABLE_VERSION_CHECK": "1",
            "RAPID_MLX_TELEMETRY": "0",
            "RAPID_MLX_DEPENDENCY_REPAIR_RETRIED": "1"
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let identity = UUID()
        let id = profile.id
        process.terminationHandler = { [weak self] exited in
            let pid = Int(exited.processIdentifier)
            let status = exited.terminationStatus
            Task { @MainActor [weak self] in
                guard let self, self.children[id]?.identity == identity else { return }
                self.children.removeValue(forKey: id)
                self.onExit?(id, pid, status)
            }
        }
        children[id] = Child(process: process, identity: identity, port: profile.port)
        do {
            try process.run()
        } catch {
            children.removeValue(forKey: id)
            process.terminationHandler = nil
            throw RuntimeError("Could not start \(profile.engine.rawValue): \(error.localizedDescription)")
        }
        return Int(process.processIdentifier)
    }

    /// Requests termination, without waiting or escalating by PID. Ownership stays until the exit callback.
    func stop(_ id: String) throws {
        guard var child = children[id] else {
            throw RuntimeError("This profile has no process owned by this manager.")
        }
        guard !child.stopping, child.process.isRunning else { return }
        child.stopping = true
        children[id] = child
        child.process.terminate()
    }

    func pid(_ id: String) -> Int? {
        guard let child = children[id], child.process.isRunning else { return nil }
        return Int(child.process.processIdentifier)
    }

    /// Builds only documented foreground commands, never shell text or download/model-repository options.
    /// Basalt and oMLX do not expose a verified CLI context-window flag; reject rather than misapply it.
    static func arguments(for profile: RuntimeProfile) throws -> [String] {
        guard !profile.id.isEmpty, profile.id.utf8.count <= 128,
              !profile.id.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw RuntimeError("A profile needs a nonempty ID of at most 128 UTF-8 bytes without control characters.")
        }
        guard RuntimeCatalog.descriptor(profile.engine).family == .managed, RuntimeCatalog.descriptor(profile.engine).actions.contains(.start) else {
            throw RuntimeError("This engine cannot be launched as an owned command.")
        }
        guard let port = profile.endpoint.port, (1...65535).contains(port),
              profile.endpoint.absoluteString == "http://127.0.0.1:\(port)" else {
            throw RuntimeError("Owned commands require exactly http://127.0.0.1:port, with no path or credentials.")
        }
        if let context = profile.context, context <= 0 || context > Int(Int32.max) {
            throw RuntimeError("Context must be a positive 32-bit token count.")
        }
        let binding = ["--host", "127.0.0.1", "--port", String(port)]
        switch profile.engine {
        case .basalt:
            guard profile.context == nil else {
                throw RuntimeError("Basalt has no verified context-window CLI option; leave context unset.")
            }
            let model = try localModel(profile.model, directory: true)
            // goodmai/basalt: ServeCommand, ServeNetworkOptions, CloudFallbackOptions,
            // CLIUpdatePolicy and SessionLogOptions. --model-path bypasses Hub resolution.
            return ["serve", "--rest", "--model-path", model, "--pin-model",
                    "--no-default-config", "--no-cloud-fallback", "--no-update-check",
                    "--session-log", "off"] + binding
        case .llamaCPP:
            let model = try localModel(profile.model, directory: false)
            var args = ["--model", model, "--offline"] + binding
            if let context = profile.context { args += ["--ctx-size", String(context)] }
            return args
        case .omlx:
            guard profile.context == nil else {
                throw RuntimeError("oMLX context is a per-model setting, not a verified server CLI option.")
            }
            // jundot/omlx cli.py: serve discovers models beneath --model-dir, not --model.
            let modelRoot = try localModel(profile.model, directory: true)
            return ["serve", "--model-dir", modelRoot, "--base-path",
                    stateDirectory(for: profile).appendingPathComponent("omlx", isDirectory: true).path] + binding
        case .ds4:
            let model = try localModel(profile.model, directory: false)
            var args = ["-m", model] + binding
            if let context = profile.context { args += ["--ctx", String(context)] }
            return args
        case .rapidMLX:
            guard profile.context == nil else { throw RuntimeError("Rapid-MLX manages the context window.") }
            let model = try localModel(profile.model, directory: true)
            guard let config = LibraryScanner.readJSON(model + "/config.json"),
                  try FileManager.default.contentsOfDirectory(atPath: model).contains(where: { $0.hasSuffix(".safetensors") }) else {
                throw RuntimeError("Choose a local MLX folder with config.json and safetensors weights, not GGUF.")
            }
            guard RapidModel.supports(config) else {
                throw RuntimeError("Rapid-MLX needs BF16 or affine 4-bit EmbeddingGemma 2 weights with a group size of 64.")
            }
            let embedding = config["model_type"] as? String == "embedding_gemma2"
            let selection = embedding ? ["--embedding-model", model] : [model, "--no-spec-decode"]
            return ["--no-telemetry", "--disable-version-check", "serve"] + selection + binding +
                ["--disable-model-downloads", "--disable-disk-caches"]
        case .genie:
            let model = try localModel(profile.model, directory: nil)
            var args = ["serve", "--model", model] + binding + ["--no-vision", "--no-speculative"]
            if let context = profile.context { args += ["--context", String(context)] }
            return args
        case .mlxServe:
            // ddalcu/mlx-serve v26.12.6: direct, pinned local model; never the
            // download-capable run/pull/serve subcommands or model-folder discovery.
            let model = try localModel(profile.model, directory: nil)
            var args = ["--serve", "--model", model] + binding
            if let context = profile.context { args += ["--ctx-size", String(context)] }
            return args + ["--no-plugins", "--no-vision", "--no-drafter", "--no-mtp",
                           "--no-pld", "--no-warmup-eager", "--log-file", "off"]
        default:
            throw RuntimeError("Unsupported owned command.")
        }
    }

    /// A bind probe, not a connection to an endpoint. The caller must still check readiness:
    /// another process can acquire the port after this descriptor closes and before the child binds.
    static func portIsFree(_ port: Int) -> Bool {
        guard (1...65535).contains(port) else { return false }
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { Darwin.close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr = in_addr(s_addr: UInt32(0x7f000001).bigEndian)
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }

    /// nil permits either a model directory or a validated GGUF file.
    private static func localModel(_ path: String?, directory: Bool?) throws -> String {
        let kind = directory == true ? "directory" : directory == false ? "GGUF file" : "MLX directory or GGUF file"
        guard let path, path.hasPrefix("/"), !path.utf8.contains(0) else {
            throw RuntimeError("Select an absolute local model \(kind); remote model IDs are not launchable.")
        }
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
        let isDirectory = values.isDirectory == true
        guard FileManager.default.isReadableFile(atPath: url.path),
              (directory != false && isDirectory) || (directory != true && values.isRegularFile == true) else {
            throw RuntimeError("The local model path is not a readable \(kind).")
        }
        if !isDirectory {
            guard (path as NSString).pathExtension.lowercased() == "gguf" else {
                throw RuntimeError("This engine requires a local .gguf model file.")
            }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            guard try file.read(upToCount: 4) == Data("GGUF".utf8) else {
                throw RuntimeError("The selected file does not have a GGUF header.")
            }
        }
        return url.path
    }

    private static func stateDirectory(for profile: RuntimeProfile) -> URL {
        let environmentHome = ProcessInfo.processInfo.environment["HOME"]
        let home = environmentHome.flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
        // Encode identity, never interpolate an ID as a filesystem path (including '.' and '..').
        let key = profile.id.utf8.map { String(format: "%02x", $0) }.joined()
        return URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent("Library/Application Support/Local AI Manager/owned-servers", isDirectory: true)
            .appendingPathComponent(profile.engine.rawValue, isDirectory: true)
            .appendingPathComponent(key, isDirectory: true)
    }

    static func executable(for profile: RuntimeProfile) throws -> URL {
        let expected: String
        switch profile.engine {
        case .ollama: expected = "ollama" // private benchmark service only; not a launchable profile
        case .basalt: expected = "basalt"
        case .llamaCPP: expected = "llama-server"
        case .omlx: expected = "omlx"
        case .ds4: expected = "ds4-server"
        case .mlxServe: expected = "mlx-serve"
        case .rapidMLX, .genie: expected = profile.engine.rawValue
        default: throw RuntimeError("Unsupported owned command.")
        }
        guard let path = profile.executable, path.hasPrefix("/"), !path.utf8.contains(0),
              (path as NSString).lastPathComponent == expected else {
            throw RuntimeError("Select the absolute path to the vendor's \(expected) executable, not a shell or wrapper.")
        }
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard url.lastPathComponent == expected, values.isRegularFile == true,
              FileManager.default.isExecutableFile(atPath: url.path) else {
            throw RuntimeError("The selected \(expected) is not an executable regular vendor command.")
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let header = try file.read(upToCount: 4) ?? Data()
        if nativeHeaders.contains(header) { return url }
        // Python console entrypoints are accepted only for the two known CLIs,
        // with their exact import and call. Never run arbitrary shell wrappers.
        guard [.omlx, .rapidMLX].contains(profile.engine), let size = values.fileSize, size <= 8192 else {
            throw RuntimeError("Expected a native vendor executable; arbitrary scripts are not supported.")
        }
        try file.seek(toOffset: 0)
        guard let data = try file.read(upToCount: 8192), let source = String(data: data, encoding: .utf8),
              validEntrypoint(source, engine: profile.engine) else {
            throw RuntimeError("Select the installed \(expected) Python console entrypoint, not a shell shim.")
        }
        return url
    }

    private static func validEntrypoint(_ source: String, engine: RuntimeID) -> Bool {
        let lines = source.components(separatedBy: .newlines)
        guard let first = lines.first, first.hasPrefix("#!/") else { return false }
        let interpreter = String(first.dropFirst(2))
        let name = (interpreter as NSString).lastPathComponent
        guard name.hasPrefix("python"),
              name.dropFirst(6).allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }),
              nativePythonInterpreter(interpreter) else { return false }
        let body = lines.dropFirst().filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty && !$0.hasPrefix("#") }
        let module = engine == .rapidMLX ? "rapid_mlx.dependency_repair" : "omlx.cli"
        let call = engine == .rapidMLX ? "cli_entrypoint" : "main"
        let entry = "from \(module) import \(call)"
        let end = "    sys.exit(\(call)())"
        let classic = ["import re", "import sys", entry, "if __name__ == '__main__':",
                       "    sys.argv[0] = re.sub(r'(-script\\.pyw|\\.exe)?$', '', sys.argv[0])", end]
        let modern = ["import sys", entry, "if __name__ == '__main__':",
                      "    if sys.argv[0].endswith('.exe'):", "        sys.argv[0] = sys.argv[0][:-4]", end]
        let minimal = ["import sys", entry, "if __name__ == '__main__':", end]
        let uv = ["import sys", entry, "if __name__ == \"__main__\":",
                  "    if sys.argv[0].endswith(\"-script.pyw\"):", "        sys.argv[0] = sys.argv[0][:-11]",
                  "    elif sys.argv[0].endswith(\".exe\"):", "        sys.argv[0] = sys.argv[0][:-4]", end]
        return body == classic || body == modern || body == minimal || body == uv
    }

    static func nativePythonInterpreter(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard FileManager.default.isExecutableFile(atPath: url.path),
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey]),
              values.isRegularFile == true,
              let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        guard let header = try? file.read(upToCount: 4) else { return false }
        return nativeHeaders.contains(header)
    }
}

/// Match the native Rapid-MLX EmbeddingGemma 2 loader, including per-layer overrides.
enum RapidModel {
    static func supports(_ config: [String: Any]) -> Bool {
        guard config["model_type"] as? String == "embedding_gemma2" else { return true }
        if (config["dtype"] ?? config["torch_dtype"]) as? String == "float16" { return false }
        guard let quant = config["quantization"] as? [String: Any] else { return true }
        func compatible(_ q: [String: Any]) -> Bool {
            (q["mode"] as? String ?? "affine") == "affine" && q["bits"] as? Int == 4 && q["group_size"] as? Int == 64
        }
        return compatible(quant) && quant.values.allSatisfy { ($0 as? [String: Any]).map(compatible) ?? true }
    }
}

import Foundation

/// Software, endpoints and model copies have different identities. In particular,
/// an HTTP endpoint does not grant permission to signal the process behind it.
enum RuntimeID: String, CaseIterable, Codable, Sendable {
    case ollama, mlx, splash, splish
    case basalt, strata, llamaCPP = "llama.cpp", lmStudio = "lmstudio", llmster, omlx, openAI = "openai"
    case ds4, uzu, mtplx, tensorFold = "tensorfold", kapitsa, rapidMLX = "rapid-mlx", genie
    case mlxServe = "mlx-serve", oxil, streamlx, exo, vllmMetal = "vllm-metal", vllmMLX = "vllm-mlx"
    case sglang, mistralRS = "mistral.rs", dockerModelRunner = "docker-model-runner", localAI = "localai"
    case koboldCPP = "koboldcpp", jan, osaurus, llamaSwap = "llama-swap", llamactl
    case swama, rmlx, gmlx, gpt4all, liteRT = "litert-lm", mlc = "mlc-llm"
    case mlxOmni = "mlx-omni-server", mlxOpenAI = "mlx-openai-server"
}

enum RuntimeAction: String, Codable, CaseIterable, Sendable {
    case discover, health, listModels, currentModel, metrics, start, stop, load, unload, download, deleteModel
    case install, update, uninstall
}

enum RuntimeFamily: String, Codable, Sendable {
    case builtIn, managed, monitored, router
}

struct RuntimeDescriptor: Sendable {
    let id: RuntimeID
    let name: String
    let family: RuntimeFamily
    let minimumMacOS: Int
    let actions: Set<RuntimeAction>
    let homepage: String?
    let executables: [String]
    let applications: [String]

    init(_ id: RuntimeID, _ name: String, _ family: RuntimeFamily, minimumMacOS: Int = 26,
         actions: Set<RuntimeAction>, homepage: String? = nil,
         executables: [String] = [], applications: [String] = []) {
        self.id = id
        self.name = name
        self.family = family
        self.minimumMacOS = minimumMacOS
        self.actions = actions
        self.homepage = homepage
        self.executables = executables
        self.applications = applications
    }
}

struct RuntimeInstallation: Equatable, Codable, Sendable {
    let engine: RuntimeID
    let path: String
    let version: String?
    let executable: String?
    var llamaBuild: LlamaBuild?
}

/// An explicitly configured endpoint. It is never automatically launched at login.
struct RuntimeProfile: Codable, Equatable, Sendable, Identifiable {
    let id: String
    let engine: RuntimeID
    let endpoint: URL
    var model: String? = nil
    var context: Int? = nil
    var executable: String? = nil

    var isLocal: Bool {
        guard let host = endpoint.host?.lowercased() else { return false }
        return ["127.0.0.1", "localhost", "[::1]", "::1"].contains(host)
    }

    var port: Int { endpoint.port ?? (endpoint.scheme == "https" ? 443 : 80) }
    var isLaunchable: Bool { executable != nil }
}

enum RuntimeHealth: String, Codable, Sendable {
    case offline, starting, ready, unavailable, unauthorized, incompatible, failed
}

/// `models` are advertised/cached. Only an engine-specific observation may set `loaded`.
struct RuntimeObservation: Equatable, Codable, Sendable {
    let health: RuntimeHealth
    var models: [String] = []
    var loaded: [String] = []
    var memoryBytes: UInt64? = nil
    var message: String? = nil
}

struct RuntimeError: LocalizedError, Sendable {
    let message: String
    let shortfallBytes: UInt64?
    init(_ message: String, shortfallBytes: UInt64? = nil) {
        self.message = message
        self.shortfallBytes = shortfallBytes
    }
    var errorDescription: String? { message }
}

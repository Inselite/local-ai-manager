import Foundation

protocol RuntimeService: Sendable {
    func observe(_ profile: RuntimeProfile) async -> RuntimeObservation
    func load(_ model: String, on profile: RuntimeProfile) async throws
    func unload(_ instance: String, on profile: RuntimeProfile) async throws
}

extension RuntimeClient: RuntimeService {}

extension EngineKind {
    var runtimeID: RuntimeID {
        switch self {
        case .ollama: return .ollama
        case .mlx: return .mlx
        case .splash: return .splash
        case .splish: return .splish
        }
    }
}

/// One owner of profile state for both interactive controls and status consumers.
/// Discovery is passive. Only user-configured endpoints receive HTTP requests.
@MainActor final class RuntimeHub {
    let file: RuntimeProfiles
    private let client: any RuntimeService
    private let servers = OwnedServers()
    private(set) var installations: [RuntimeInstallation] = []
    private(set) var profiles: [RuntimeProfile] = []
    private(set) var temporary = Set<String>()
    private(set) var observations: [String: RuntimeObservation] = [:]
    private(set) var errors: [String: String] = [:]
    private(set) var configurationError: String?
    var changed: (() -> Void)?
    var event: ((String, [String: Any]) -> Void)?
    var blocked: ((RuntimeProfile) -> String?)?

    private struct Request {
        let generation: UUID
        let action: RuntimeAction
        let task: Task<Void, Never>
    }
    private var requests: [String: Request] = [:]
    private var starts: [String: Date] = [:]
    private var stopping = Set<String>()
    private var nextPoll: [String: Date] = [:]
    private var launched: [String: Int] = [:]

    init(file: RuntimeProfiles, client: any RuntimeService = RuntimeClient()) {
        self.file = file
        self.client = client
        servers.onExit = { [weak self] id, pid, code in
            guard let self, self.launched[id] == pid else { return }
            self.launched[id] = nil
            self.invalidate(id)
            self.starts[id] = nil
            let requested = self.stopping.remove(id) != nil
            let message = requested ? nil : "Server exited (status \(code))."
            if !requested { self.errors[id] = message }
            self.observations[id] = RuntimeObservation(health: .offline, message: message)
            if self.temporary.remove(id) != nil {
                self.profiles.removeAll { $0.id == id }
                self.observations[id] = nil
                self.nextPoll[id] = nil
                self.errors[id] = nil
                if let message { self.temporaryFailure?(message) }
            }
            self.event?("server_exit", ["profile": id, "status": code, "requested": requested])
            self.changed?()
        }
    }

    func setInstallations(_ found: [RuntimeInstallation], native: [EngineKind: EngineState]) {
        // The native scanner knows about custom launchers and Python environments.
        // Prefer its version when a passive discovery found the same installation.
        var result = found
        for kind in EngineKind.allCases {
            guard let state = native[kind], state.installed, let root = state.root else { continue }
            let index = result.firstIndex { $0.engine == kind.runtimeID && $0.path == root }
            let item = RuntimeInstallation(engine: kind.runtimeID, path: root, version: state.version,
                                           executable: index.flatMap { result[$0].executable })
            if let index { result[index] = item } else { result.append(item) }
        }
        installations = result
    }

    /// Machine-readable discovery for support and fixtures. No launches, endpoint calls or updates.
    func printInventory(home: String, mlxBinDir: String?, splishRoot: String?) throws {
        struct Entry: Encodable {
            let engine: RuntimeID
            let name: String
            let family: RuntimeFamily
            let minimumMacOS: Int
            let actions: [String]
            let installations: [RuntimeInstallation]
            let profiles: [String]
        }
        let installations = RuntimeCatalog.discover(home: home, mlxBinDir: mlxBinDir, splishRoot: splishRoot)
        let configured = try file.read()
        let entries = RuntimeCatalog.all.map { item in
            Entry(engine: item.id, name: item.name, family: item.family, minimumMacOS: item.minimumMacOS,
                  actions: item.actions.map(\.rawValue).sorted(),
                  installations: installations.filter { $0.engine == item.id },
                  profiles: configured.filter { $0.engine == item.id }.map(\.id))
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        print(String(decoding: try encoder.encode(entries), as: UTF8.self))
    }

    func reload() throws {
        do {
            let updated = try file.read() + profiles.filter { temporary.contains($0.id) }
            try RuntimeProfiles.validate(updated)
            for profile in profiles where !updated.contains(profile) {
                if isChanging(profile.id) || launched[profile.id] != nil {
                    throw RuntimeError("Stop \(profile.id) or wait for its operation to finish before editing the profile.")
                }
            }
            for profile in profiles where !updated.contains(profile) {
                invalidate(profile.id)
                observations[profile.id] = nil
                nextPoll[profile.id] = nil
                errors[profile.id] = nil
            }
            configurationError = nil
            profiles = updated
            changed?()
        } catch {
            configurationError = error.localizedDescription
            throw error
        }
    }

    func pid(_ id: String) -> Int? { servers.pid(id) }
    var ownedInstances: [(RuntimeProfile, Int)] {
        profiles.compactMap { profile in pid(profile.id).map { (profile, $0) } }
    }

    func isChanging(_ id: String) -> Bool {
        if starts[id] != nil || stopping.contains(id) { return true }
        return requests[id].map { $0.action != .health } ?? false
    }

    func localOwner(port: Int) -> String? {
        profiles.first { $0.isLocal && $0.port == port && (launched[$0.id] != nil || isChanging($0.id)) }?.id
    }

    var busyLocally: Bool { profiles.contains { $0.isLocal && isChanging($0.id) } }

    func canCancelRequest(_ id: String) -> Bool {
        requests[id].map { $0.action != .health && !$0.task.isCancelled } ?? false
    }

    func actions(for profile: RuntimeProfile) -> Set<RuntimeAction> {
        guard profiles.contains(profile) else { return [] }
        let id = profile.id
        let engine = RuntimeCatalog.descriptor(profile.engine)
        var actions: Set<RuntimeAction> = [.health, .listModels]
        if engine.actions.contains(.currentModel) { actions.insert(.currentModel) }
        guard profile.isLocal else { return actions }
        if pid(id) != nil && !stopping.contains(id) { actions.insert(.stop) }
        guard !isChanging(id), configurationError == nil else { return actions }
        if profile.isLaunchable && launched[id] == nil && observations[id]?.health != .ready &&
            ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= engine.minimumMacOS {
            actions.insert(.start)
        }
        if let observation = observations[id], observation.health == .ready {
            // Launch profiles pin Basalt's local model; switching is only for independently configured servers.
            if !observation.models.isEmpty && !(profile.engine == .basalt && profile.isLaunchable) { actions.insert(.load) }
            if !observation.loaded.isEmpty { actions.insert(.unload) }
        }
        return actions.intersection(engine.actions)
    }

    func refresh(visible: Bool, force: Bool = false, now: Date = Date()) {
        for profile in profiles {
            let id = profile.id
            guard requests[id] == nil, !stopping.contains(id) else { continue }
            if let start = starts[id], now.timeIntervalSince(start) >= 300 {
                starts[id] = nil
                let message = "No response after five minutes. Check the server or stop it and try again."
                errors[id] = message
                observations[id] = RuntimeObservation(health: .failed, message: message)
                changed?()
                continue
            }
            guard force || (nextPoll[id] ?? .distantPast) <= now else { continue }
            let delay: TimeInterval = starts[id] != nil ? 2 : (visible ? 5 : 30)
            nextPoll[id] = now.addingTimeInterval(delay)
            poll(profile)
        }
    }

    private func poll(_ profile: RuntimeProfile) {
        let id = profile.id
        let token = UUID()
        let task = Task { [weak self, client] in
            let observation = await client.observe(profile)
            guard let self, !Task.isCancelled, self.requests[id]?.generation == token else { return }
            self.requests[id] = nil
            if self.starts[id] != nil {
                guard observation.health == .ready else { return }
                self.starts[id] = nil
                self.event?("server_ready", ["profile": id])
            }
            if self.observations[id] != observation {
                self.observations[id] = observation
                self.changed?()
            }
        }
        requests[id] = Request(generation: token, action: .health, task: task)
    }

    private func invalidate(_ id: String) {
        requests.removeValue(forKey: id)?.task.cancel()
    }

    private func authorize(_ profile: RuntimeProfile, action: RuntimeAction) throws {
        if let reason = blocked?(profile) { throw RuntimeError(reason) }
        guard actions(for: profile).contains(action) else {
            throw RuntimeError("\(profile.id) changed or does not support this operation. Refresh its status.")
        }
    }

    var temporaryFailure: ((String) -> Void)?

    /// A one-shot library load participates in the same port, ownership, and
    /// deletion guards as a saved profile, but is never persisted or replayed.
    func startTemporary(_ profile: RuntimeProfile) throws {
        try RuntimeProfiles.validate(profiles + [profile])
        profiles.append(profile)
        temporary.insert(profile.id)
        do { try start(profile) }
        catch {
            temporary.remove(profile.id)
            profiles.removeLast()
            throw error
        }
    }

    func start(_ profile: RuntimeProfile) throws {
        try authorize(profile, action: .start)
        let id = profile.id
        let pid = try servers.start(profile)
        invalidate(id)
        launched[id] = pid
        starts[id] = Date()
        errors[id] = nil
        observations[id] = RuntimeObservation(health: .starting)
        nextPoll[id] = nil
        event?("server_start", ["profile": id, "engine": profile.engine.rawValue, "pid": pid])
        changed?()
    }

    func stop(_ id: String) throws {
        guard !stopping.contains(id), pid(id) != nil else { throw RuntimeError("This server is not owned by the app.") }
        try servers.stop(id)
        stopping.insert(id)
        starts[id] = nil
        invalidate(id)
        changed?()
    }

    func perform(_ action: RuntimeAction, model: String, on profile: RuntimeProfile) throws {
        let id = profile.id
        try authorize(profile, action: action)
        guard let observation = observations[id],
              (action == .load && observation.models.contains(model)) ||
              (action == .unload && observation.loaded.contains(model)) else {
            throw RuntimeError("This model is no longer available on \(id).")
        }
        invalidate(id)
        let token = UUID()
        errors[id] = nil
        let task = Task { [weak self, client] in
            var failure: String?
            do {
                try Task.checkCancellation()
                if action == .load { try await client.load(model, on: profile) }
                else { try await client.unload(model, on: profile) }
            } catch { failure = error.localizedDescription }
            guard let self, self.requests[id]?.generation == token else { return }
            self.requests[id] = nil
            self.errors[id] = failure
            self.event?("server_\(action.rawValue)", ["profile": id, "ok": failure == nil])
            self.poll(profile)
            self.changed?()
        }
        requests[id] = Request(generation: token, action: action, task: task)
        changed?()
    }

    func cancelRequest(_ id: String) {
        guard let request = requests[id], request.action != .health else { return }
        request.task.cancel()
        // Aborting the HTTP exchange cannot roll back work the engine accepted.
        // Keep the reservation until the request returns and reconcile via a fresh poll.
    }

    func deletionBlocker(for instance: LibraryInstance) -> String? {
        if let configurationError { return configurationError }
        if busyLocally { return "Wait for the local server operation to finish." }
        for profile in profiles where profile.isLocal {
            var names = observations[profile.id]?.loaded ?? []
            if let model = profile.model { names.append(model) }
            if names.contains(where: { instance.references($0) }) {
                return "Used by server profile “\(profile.id)”. Review its configuration first."
            }
        }
        return nil
    }
}

extension LibraryInstance {
    func usesDigest(_ digest: String) -> Bool {
        files.keys.contains { path in
            let blob = (path as NSString).lastPathComponent
            return blob == digest || blob == "sha256-" + digest
        }
    }

    /// Match the repository, canonical snapshot, or the actual file (including GGUF symlinks).
    func references(_ value: String) -> Bool {
        if value.caseInsensitiveCompare(ref) == .orderedSame || repo?.caseInsensitiveCompare(value) == .orderedSame { return true }
        guard value.hasPrefix("/") || value.hasPrefix("~/") else { return false }
        let path = (AppPaths.expand(value) as NSString).resolvingSymlinksInPath
        if files[path] != nil { return true }
        // Other quants in the same cache directory are distinct files.
        if (value as NSString).pathExtension.lowercased() == "gguf" { return ggufPath == value }
        if let repoDir, ModelLocation(repo: repo, directory: repoDir).matches(path) { return true }
        return files.keys.contains { $0.hasPrefix(path + "/") }
    }
}

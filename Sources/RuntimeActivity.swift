import Foundation

/// A server's advertised catalog is not an inventory of resident weights. One
/// endpoint may host several instances; its memory report belongs to it once.
struct RuntimeActivity {
    enum Source {
        case ollama(OllamaLoaded)
        case mlx(MlxServerState)
        case splash(SplashServerState)
        case profile(RuntimeProfile, instance: String?, pid: Int?)
        case api(UUID)
    }

    struct Item {
        let key: String
        let engine: RuntimeID
        let name: String
        let port: Int?
        let local: Bool
        let memoryGB: Double?
        let source: Source
        var starting = false
        var model = true
        var detail = ""
    }

    private(set) var items: [Item] = []
    private(set) var engines: [RuntimeID] = []
    private(set) var memoryGB = 0.0
    private(set) var missingMemory = false
    private(set) var modelCount = 0
    private var localPorts = Set<Int>()

    private mutating func append(_ item: Item, includedInServerTotal: Bool = false) {
        items.append(item)
        if item.model { modelCount += 1 }
        if item.local, let port = item.port { localPorts.insert(port) }
        if item.local, let gb = item.memoryGB, gb.isFinite && gb > 0 { memoryGB += gb }
        else if item.local && item.model && !includedInServerTotal { missingMemory = true }
    }

    mutating func collectNative(_ panel: PanelModel, ollama: String) {
        let address = URL(string: ollama)
        let local = ["127.0.0.1", "localhost", "[::1]", "::1"].contains(address?.host?.lowercased() ?? "")
        if panel.ollamaUp {
            if local, let port = address?.port { localPorts.insert(port) }
            for m in panel.loaded {
                append(Item(key: "ollama:\(m.name)", engine: .ollama, name: shortModelName(m.name), port: address?.port,
                            local: local, memoryGB: m.sizeGB > 0 ? m.sizeGB : nil, source: .ollama(m)))
            }
        }
        for s in panel.mlxServers where s.running && !localPorts.contains(s.port) {
            let size = s.weightsGB > 0 ? s.weightsGB : s.rssGB
            append(Item(key: "mlx:\(s.port):\(s.pid ?? 0)", engine: .mlx, name: shortModelName(s.name), port: s.port,
                        local: true, memoryGB: size > 0 ? size : nil, source: .mlx(s)))
        }
        for s in panel.splashServers where s.running && !localPorts.contains(s.port) {
            append(Item(key: "splash:\(s.id):\(s.pid ?? 0)", engine: s.engine == "Splish" ? .splish : .splash,
                        name: s.shortName, port: s.port, local: true, memoryGB: s.memGB > 0 ? s.memGB : nil,
                        source: .splash(s), starting: !s.ready, model: s.ready))
        }
    }

    mutating func collectProfile(_ profile: RuntimeProfile, observed: RuntimeObservation?, pid: Int?, changing: Bool) {
        guard !profile.isLocal || !localPorts.contains(profile.port) else { return }
        let loaded = observed?.loaded ?? []
        let starting = observed?.health == .starting
        guard pid != nil || starting || changing || !loaded.isEmpty else { return }
        let size = observed?.memoryBytes.map { Double($0) / 1_073_741_824 }
        let prefix = "profile:\(profile.id.utf8.count):\(profile.id):\(pid ?? 0):"
        if loaded.isEmpty {
            // These foreground adapters pin one explicit path. Directory-based oMLX
            // and generic compatible endpoints never imply a loaded model.
            let pinned = pid != nil && [.llamaCPP, .ds4, .mlxServe, .rapidMLX].contains(profile.engine) ? profile.model : nil
            let name = pinned.map { path in
                let directory = (path as NSString).deletingLastPathComponent
                if (directory as NSString).lastPathComponent == "snapshots",
                   let repo = LibraryScanner.repoID(fromDir: (directory as NSString).deletingLastPathComponent) { return shortModelName(repo) }
                return (path as NSString).lastPathComponent
            } ?? profile.id
            let status = changing && !starting ? "Changing" : observed?.health.rawValue.capitalized ?? "Checking"
            append(Item(key: prefix + "server", engine: profile.engine, name: name, port: profile.port, local: profile.isLocal,
                        memoryGB: size, source: .profile(profile, instance: nil, pid: pid), starting: starting,
                        model: pinned != nil && observed?.health == .ready, detail: status))
        } else {
            for (index, id) in loaded.enumerated() {
                let label = loaded.count > 1 && size != nil ? "Server total" : ""
                append(Item(key: prefix + "model:" + id, engine: profile.engine, name: id, port: profile.port, local: profile.isLocal,
                            memoryGB: index == 0 ? size : nil, source: .profile(profile, instance: id, pid: pid),
                            starting: starting, detail: changing ? "Changing" : index == 0 ? label : ""),
                       includedInServerTotal: index > 0 && (size ?? 0) > 0)
            }
        }
    }

    @MainActor init(app: AppDelegate) {
        let api = app.localAPI, hub = app.runtimeHub
        if api.phase != .stopped { localPorts.insert(api.port) }
        if let model = api.model {
            localPorts.insert(model.privatePort)
            append(Item(key: "api:\(model.token)", engine: model.engine, name: model.name, port: api.port, local: true,
                        memoryGB: model.memoryBytes.map { Double($0) / 1_073_741_824 }, source: .api(model.token),
                        detail: api.busy ? "Local API · Busy" : api.manual.map { "Custom · Loop \($0.loop.title)" } ?? "Local API"))
        }
        collectNative(app.model, ollama: app.ollamaBase)
        var available = Set(hub.installations.map(\.engine))
        for engine in app.model.engines.values where engine.installed { available.insert(engine.kind.runtimeID) }
        if app.model.ollamaUp { available.insert(.ollama) }
        for profile in hub.profiles {
            let observed = hub.observations[profile.id]
            if observed?.health == .ready { available.insert(profile.engine) }
            collectProfile(profile, observed: observed, pid: hub.pid(profile.id), changing: hub.isChanging(profile.id))
        }
        available.formUnion(items.map(\.engine))
        engines = RuntimeCatalog.all.compactMap { available.contains($0.id) ? $0.id : nil }
    }

    init() {}
}

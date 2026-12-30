import AppKit

/// Native adapters and profile servers must agree about local ports. A compatible
/// HTTP response is never evidence of process ownership or RAM consumption.
@MainActor extension AppDelegate {
    func reloadRuntimeProfiles() {
        do {
            try runtimeHub.reload()
            runtimeHub.refresh(visible: true, force: true)
        } catch {
            model.operationError = error.localizedDescription
            pushUpdate()
        }
    }

    func portBlocker(_ port: Int, for target: HFJob.Target?) -> String? {
        guard (1...65535).contains(port) else { return "Choose a port between 1 and 65535." }
        if localAPI.phase != .stopped && (port == localAPI.port || port == localAPI.model?.privatePort) {
            return "Port \(port) is reserved by the local API."
        }
        let owner: String?
        if target != .mlx && (model.reservedMlxPort == port || model.mlxServers.contains { $0.port == port && $0.running }) {
            owner = "MLX"
        } else if target != .splash && (model.reservedSplashPort == port || model.splashServers.contains { $0.port == port && $0.running }) {
            owner = "Splash or Splish"
        } else if let url = URL(string: ollamaBase), url.port == port,
                  let host = url.host, ["127.0.0.1", "localhost", "[::1]"].contains(host.lowercased()) {
            owner = "Ollama"
        } else if target != nil {
            owner = runtimeHub.localOwner(port: port)
        } else { owner = nil }
        return owner.map { "Port \(port) is reserved by \($0). Choose another port or stop the server first." }
    }

    func nativePortAvailable(_ port: Int, for target: HFJob.Target) -> Bool {
        guard let message = portBlocker(port, for: target) else { return true }
        model.operationError = message
        pushUpdate()
        return false
    }

    func profileLoadChoices() -> [ModelLoadChoice] {
        var result: [ModelLoadChoice] = []
        for profile in runtimeHub.profiles where profile.isLocal && runtimeBlocker(profile) == nil {
            let actions = runtimeHub.actions(for: profile)
            let name = RuntimeCatalog.descriptor(profile.engine).name
            let identity = "\(profile.id.utf8.count):\(profile.id):\(profile.endpoint):\(profile.executable ?? ""):\(profile.model ?? ""):\(profile.context ?? 0)"
            if actions.contains(.start) {
                let model = profile.model.map { ($0 as NSString).lastPathComponent } ?? profile.id
                result.append(.init(key: "start:\(identity)", name: "\(model) · \(profile.id)", engine: name,
                                    detail: "Start \(profile.id) on :\(profile.port) with its saved local configuration.") { [weak self] in
                    try self?.runtimeHub.start(profile)
                })
            }
            if actions.contains(.load), let observed = runtimeHub.observations[profile.id] {
                for model in observed.models where !observed.loaded.contains(model) {
                    result.append(.init(key: "load:\(identity):\(model)", name: "\(model) · \(profile.id)", engine: name,
                                        detail: "Load the cached model on \(profile.id) · :\(profile.port)") { [weak self] in
                        try self?.changeProfileModel(profile, model: model)
                    })
                }
            }
        }
        return result
    }

    func runtimeBlocker(_ profile: RuntimeProfile) -> String? {
        if let job = model.tuningJob { return "\(job) — wait for it to finish." }
        if packageOperation != nil { return "Wait for llama.cpp maintenance to finish." }
        if model.deleting { return "Wait for the model deletion to finish." }
        if let busy = model.engineJobs.values.first(where: { !$0.failed }) {
            return "Wait for \(busy.kind.rawValue) maintenance to finish."
        }
        if profile.isLocal { return portBlocker(profile.port, for: nil) }
        return nil
    }
}

/// Thin access point for the existing popover. All decisions and lifecycle state
/// remain in RuntimeHub so a second surface need not own any timers or processes.
@MainActor private final class RuntimeMenuItem: NSMenuItem {
    private let run: () -> Void
    init(_ title: String, run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError("Programmatic menu item") }
    @objc private func invoke() { run() }
}

@MainActor extension AppDelegate {
    func runtimeMenu(only selected: RuntimeProfile? = nil) -> NSMenu {
        let menu = NSMenu()
        let hub = runtimeHub
        func info(_ text: String, in parent: NSMenu) {
            parent.addItem(NSMenuItem(title: text, action: nil, keyEquivalent: ""))
        }
        func add(_ title: String, to parent: NSMenu, _ run: @escaping (AppDelegate) throws -> Void) {
            parent.addItem(RuntimeMenuItem(title) { [weak self] in
                guard let self else { return }
                do { try run(self) }
                catch { self.model.operationError = error.localizedDescription; self.pushUpdate() }
            })
        }
        func group(_ title: String, in parent: NSMenu) -> NSMenu {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let child = NSMenu()
            item.submenu = child
            parent.addItem(item)
            return child
        }
        if selected != nil { info("Actions", in: menu) }
        if let issue = hub.configurationError { info(issue, in: menu) }
        if hub.profiles.isEmpty { info("No additional servers configured", in: menu) }
        for profile in hub.profiles where selected == nil || selected == profile {
            let id = profile.id
            let descriptor = RuntimeCatalog.descriptor(profile.engine)
            let status = hub.observations[id]
            let row = selected == nil ? group("\(id) · \(status?.health.rawValue ?? "checking")", in: menu) : menu
            info("\(descriptor.name) · \(profile.endpoint.absoluteString)", in: row)
            if let reason = hub.errors[id] ?? status?.message { info(reason, in: row) }
            if let loaded = status?.loaded, !loaded.isEmpty { info("Loaded: " + loaded.joined(separator: ", "), in: row) }
            let actions = hub.actions(for: profile)
            if actions.contains(.start) { add("Start", to: row) { try $0.runtimeHub.start(profile) } }
            if actions.contains(.stop), let pid = hub.pid(id) {
                add("Stop", to: row) { app in
                    guard app.runtimeHub.pid(id) == pid else { throw RuntimeError("This instance has already stopped.") }
                    try app.runtimeHub.stop(id)
                }
            }
            if hub.canCancelRequest(id) {
                add("Cancel Request", to: row) { $0.runtimeHub.cancelRequest(id) }
            }
            if let status, !status.models.isEmpty {
                let canLoad = actions.contains(.load)
                let list = group(canLoad ? "Load Model" : "Available Models", in: row)
                for model in status.models {
                    if canLoad {
                        add(model, to: list) { app in
                            try app.changeProfileModel(profile, model: model)
                        }
                    } else { info(model, in: list) }
                }
            }
            if actions.contains(.unload), let status {
                let list = group("Unload Instance", in: row)
                for instance in status.loaded {
                    add(instance, to: list) { try $0.runtimeHub.perform(.unload, model: instance, on: profile) }
                }
            }
        }
        if selected != nil { return menu }
        for job in model.jobs.running {
            add("Cancel \(job.target.rawValue): \(job.model)", to: menu) { $0.cancelHFJob(job.id) }
        }
        menu.addItem(.separator())
        let detected = group("Detected Installations", in: menu)
        if hub.installations.isEmpty { info("No installations detected", in: detected) }
        for item in hub.installations {
            let name = RuntimeCatalog.descriptor(item.engine).name
            let label = name + (item.version.map { " · \($0)" } ?? "") + " — " + EngineScanner.tilde(item.path)
            add(label, to: detected) { _ in
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
            }
        }
        add("Edit Server Profiles…", to: menu) { app in
            let file = app.runtimeHub.file
            try file.createIfMissing()
            guard let editor = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit") else {
                NSWorkspace.shared.activateFileViewerSelecting([file.url]); return
            }
            NSWorkspace.shared.open([file.url], withApplicationAt: editor, configuration: NSWorkspace.OpenConfiguration())
        }
        add("Reload Server Profiles", to: menu) { $0.reloadRuntimeProfiles() }
        return menu
    }
}

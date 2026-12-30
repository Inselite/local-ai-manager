import Foundation

/// A cached checkpoint is one library copy, even when several engines can use it.
/// Never pass a repo ID to a download-capable launcher or reuse a draft as a target.
@MainActor extension AppDelegate {
    func additionalLoadChoices(_ copy: LibraryInstance, name: String) -> [ModelLoadChoice] {
        guard !model.deleting, packageOperation == nil, !preparingModel else { return [] }
        var choices: [ModelLoadChoice] = []
        if let path = copy.ggufPath, copy.place == "Splish", !model.splashStoreInstalled.contains(copy.ref),
           model.startBlocker(.splash) == nil, FileManager.default.isExecutableFile(atPath: Self.splashCLI) {
            let snapshot = URL(fileURLWithPath: path).deletingLastPathComponent()
            let revision = snapshot.lastPathComponent
            if snapshot.deletingLastPathComponent().lastPathComponent == "snapshots", revision.count == 40,
               revision.allSatisfy(\.isHexDigit) {
                choices.append(.init(key: "splash-cache:\(copy.id):\(revision)", name: name, engine: "Splash",
                                     detail: "Reuse the cached Splish checkpoint offline. Splash may prepare new local caches.") { [weak self] in
                    guard let self else { return }
                    try self.requireCurrent(copy)
                    self.serveInSplash(copy.ref, languageOnly: copy.languageOnly, engine: "Splash", cachedRevision: revision)
                })
            }
        }
        let engines: [RuntimeID]
        if copy.ggufPath != nil { engines = [.llamaCPP, .mlxServe] }
        else if copy.backend == .mlx && copy.rapidCompatible { engines = [.rapidMLX] }
        else { return choices }
        for engine in engines {
            let available = runtimeHub.installations.contains { install in
                if engine == .llamaCPP { return install.llamaBuild != nil }
                return install.engine == engine && install.executable?.hasSuffix("/" + engine.rawValue) == true
            }
            guard available else { continue }
            let title = RuntimeCatalog.descriptor(engine).name
            let path = copy.ggufPath ?? copy.ref
            let detail = engine == .rapidMLX ? "Serve the local safetensors folder. Model downloads are disabled." :
                "Use the cached GGUF on a private local port. No new model download."
            choices.append(.init(key: "\(engine.rawValue):\(copy.id):\(path)", name: name, engine: title, detail: detail) { [weak self] in
                try self?.startLibraryServer(copy, engine: engine, path: path)
            })
        }
        return choices
    }

    private func requireCurrent(_ copy: LibraryInstance) throws {
        guard !model.deleting, packageOperation == nil, !runtimeHub.busyLocally,
              let entry = model.library?.models.first(where: { entry in
                  entry.instances.contains { $0.id == copy.id && $0.ggufPath == copy.ggufPath && $0.files == copy.files }
              }), !liveKeys().contains(entry.key) else {
            throw RuntimeError("The model is in use or the selection changed. Refresh the library first.")
        }
    }

    private func startLibraryServer(_ copy: LibraryInstance, engine: RuntimeID, path: String) throws {
        guard !preparingModel else { throw RuntimeError("Wait for the model check to finish.") }
        try requireCurrent(copy)
        preparingModel = true
        model.operationError = nil
        pushUpdate()
        let installations = runtimeHub.installations
        let context = engine == .rapidMLX ? nil : contextWindowTokens(for: copy.backend, ref: copy.ref) ?? 4096
        Task {
            defer { preparingModel = false; pushUpdate() }
            do {
                let installation = try await Task.detached(priority: .userInitiated) {
                    let model = try BenchmarkModel.select(path)
                    guard model.directory == (engine == .rapidMLX),
                          model.directory || copy.files[model.source.path] != nil else {
                        throw RuntimeError("The selected checkpoint changed. Refresh the library first.")
                    }
                    let metadata = try BenchmarkInspector.inspect(url: model.source, displayName: model.label)
                    let installation: RuntimeInstallation
                    if engine == .llamaCPP {
                        let wanted: LlamaBuild = metadata.family == "dory2" ? .dory : .standard
                        guard let install = installations.first(where: { $0.llamaBuild == wanted }) else {
                            throw RuntimeError("Install the \(wanted.rawValue) llama.cpp runtime in Engines first.")
                        }
                        _ = try wanted.verify(URL(fileURLWithPath: install.path))
                        installation = install
                    } else {
                        guard let found = installations.first(where: { $0.engine == engine && $0.executable?.hasSuffix("/" + engine.rawValue) == true }) else {
                            throw RuntimeError("The selected launcher is unavailable. Refresh Engines.")
                        }
                        installation = found
                    }
                    let window = context ?? min(metadata.contextLimit ?? 4096, 4096)
                    let estimate = try BenchmarkInspector.memory(metadata, engine: engine, context: window)
                    try BenchmarkResources.sample().check(estimate: estimate.estimatedBytes)
                    return installation
                }.value
                try requireCurrent(copy)
                guard runtimeHub.installations.contains(installation), let executable = installation.executable else {
                    throw RuntimeError("The launcher changed. Refresh and try again.")
                }
                guard let port = (8090...8190).first(where: { port in
                    portBlocker(port, for: nil) == nil && !runtimeHub.profiles.contains { $0.isLocal && $0.port == port } && OwnedServers.portIsFree(port)
                }) else { throw RuntimeError("No free local server port between 8090 and 8190.") }
                let profile = RuntimeProfile(id: "\(RuntimeCatalog.descriptor(engine).name) :\(port)", engine: engine,
                    endpoint: URL(string: "http://127.0.0.1:\(port)")!, model: path, context: context, executable: executable)
                try runtimeHub.startTemporary(profile)
            } catch { model.operationError = error.localizedDescription }
        }
    }
}

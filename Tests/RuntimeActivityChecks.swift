import Foundation

@MainActor enum RuntimeActivityChecks {
    static func run(home: String) async throws {
        let panel = PanelModel()
        panel.ollamaUp = true
        panel.loaded = [OllamaLoaded(name: "same", sizeGB: 3, contextLength: 2048, expiresAt: nil)]
        panel.mlxServers = [MlxServerState(name: "same", port: 8010, binary: "", args: [], running: true, pid: 11, rssGB: 4, weightsGB: 5)]
        panel.splashServers = [SplashServerState(port: 8020, running: true, ready: false, pid: 12, model: "same", memGB: 6, engine: "Splish")]
        var activity = RuntimeActivity()
        activity.collectNative(panel, ollama: "http://127.0.0.1:11434")
        precondition(activity.items.map(\.engine) == [.ollama, .mlx, .splish] && activity.memoryGB == 14)
        precondition(Set(activity.items.map(\.key)).count == 3 && activity.items.last?.starting == true)
        precondition(activity.modelCount == 2, "Starting servers must not inflate the active model count")
        func endpoint(_ engine: RuntimeID, _ port: Int) -> RuntimeProfile {
            RuntimeProfile(id: "\(engine.rawValue)-\(port)", engine: engine, endpoint: URL(string: "http://127.0.0.1:\(port)")!)
        }
        let listed = RuntimeObservation(health: .ready, models: ["advertised"])
        activity.collectProfile(endpoint(.openAI, 8030), observed: listed, pid: nil, changing: false)
        precondition(activity.items.count == 3, "A router listing was counted as loaded")
        let loaded = RuntimeObservation(health: .ready, models: ["one"], loaded: ["first", "second"], memoryBytes: 7 << 30)
        activity.collectProfile(endpoint(.lmStudio, 8040), observed: loaded, pid: nil, changing: false)
        activity.collectProfile(endpoint(.llmster, 8040), observed: loaded, pid: nil, changing: false)
        activity.collectProfile(endpoint(.openAI, 8010), observed: loaded, pid: nil, changing: false)
        precondition(activity.memoryGB == 21 && activity.items.count == 5, "Duplicate endpoint or per-instance allocation inflated memory")
        precondition(!activity.missingMemory, "A complete server total was treated as missing for the second instance")
        let remote = RuntimeProfile(id: "Lab", engine: .strata, endpoint: URL(string: "https://example.invalid")!)
        activity.collectProfile(remote, observed: loaded, pid: nil, changing: false)
        precondition(activity.memoryGB == 21 && activity.items.last?.local == false)
        activity.collectProfile(endpoint(.omlx, 8050), observed: listed, pid: 44, changing: false)
        precondition(activity.items.last?.model == false, "An owned model directory was mistaken for resident weights")
        var gguf = endpoint(.llamaCPP, 8060)
        gguf.model = "/tmp/fixture.gguf"
        activity.collectProfile(gguf, observed: listed, pid: 45, changing: false)
        precondition(activity.items.last?.name == "fixture.gguf" && activity.missingMemory && activity.memoryGB == 21)
        let otherQuant = LibraryInstance(backend: .hf, ref: "other", repoDir: "/tmp", weightsBytes: 1,
                                         files: ["/tmp/other": 1], ggufPath: "/tmp/other.gguf")
        precondition(!otherQuant.references(gguf.model!), "An active quant hid another file in the same repository")
        let hub = RuntimeHub(file: RuntimeProfiles(url: URL(fileURLWithPath: home + "/temporary.json")))
        BackendChecks.rejects { try hub.startTemporary(gguf) }
        precondition(hub.profiles.isEmpty && hub.temporary.isEmpty && !FileManager.default.fileExists(atPath: hub.file.url.path))
        print("PASS: active vs advertised, remote exclusion, per-endpoint memory, session identity and launch rollback")
        if let path = ProcessInfo.processInfo.environment["LOCAL_AI_TEST_GGUF"],
           let state = ProcessInfo.processInfo.environment["LOCAL_AI_TEST_RUNTIME_STATE"] {
            try await realGGUF(path: path, state: URL(fileURLWithPath: state))
        }
    }

    /// Explicit opt-in only. Exercise actual app-owned launch, port conflict, reload,
    /// readiness and reaping without writing profiles or contacting existing services.
    private static func realGGUF(path: String, state: URL) async throws {
        let app = AppDelegate()
        let installations = LlamaBuild.allCases.compactMap { $0.installation(state: state) }
        app.runtimeHub.setInstallations(installations, native: [:])
        let target = try BenchmarkModel.select(path)
        let metadata = try BenchmarkInspector.inspect(url: target.source, displayName: target.label)
        let bytes = Double(metadata.weightBytes)
        let copy = LibraryInstance(backend: .hf, ref: target.label, weightsBytes: bytes, files: [target.source.path: bytes], ggufPath: path)
        precondition(!app.additionalLoadChoices(copy, name: target.label).contains { $0.engine == "Rapid-MLX" })
        let entry = LibraryModel(key: target.label.lowercased(), name: target.label, instances: [copy])
        app.model.library = LibrarySnapshot(models: [entry], diskBytes: bytes, duplicates: [], freeBytes: 0, scannedAt: Date())
        guard let candidate = app.additionalLoadChoices(copy, name: entry.name).first(where: { $0.engine == "llama.cpp" }) else {
            throw RuntimeError("No managed GGUF launcher found")
        }
        try candidate.perform()
        let deadline = ContinuousClock.now + .seconds(100)
        let hub = app.runtimeHub
        defer { for (profile, _) in hub.ownedInstances { try? hub.stop(profile.id) } }
        var sawStarting = false
        while app.preparingModel || hub.profiles.first.map({ hub.observations[$0.id]?.health != .ready }) == true {
            guard ContinuousClock.now < deadline else { throw RuntimeError("GGUF launch took too long") }
            try await Task.sleep(for: .milliseconds(250))
            if let profile = hub.profiles.first, hub.observations[profile.id]?.health == .starting {
                precondition(app.liveKeys().contains(entry.key) && app.deleteBlocker(copy) != nil)
                sawStarting = true
            }
            hub.refresh(visible: true, force: true)
        }
        guard let (profile, _) = hub.ownedInstances.first else { throw RuntimeError(app.model.operationError ?? "No owned server") }
        precondition(sawStarting, "Expected an owned starting state before readiness")
        try hub.reload()
        precondition(app.portBlocker(profile.port, for: .mlx) != nil && app.deleteBlocker(copy) != nil)
        precondition(app.liveKeys().contains(entry.key) && RuntimeActivity(app: app).modelCount == 1)
        let expected: LlamaBuild = metadata.family == "dory2" ? .dory : .standard
        precondition(installations.contains { $0.llamaBuild == expected && $0.executable == profile.executable })
        try hub.stop(profile.id)
        while !hub.temporary.isEmpty {
            guard ContinuousClock.now < deadline else { throw RuntimeError("GGUF did not exit") }
            try await Task.sleep(for: .milliseconds(50))
        }
        precondition(hub.ownedInstances.isEmpty && hub.profiles.isEmpty && app.model.activity.items.isEmpty)
        print("PASS: real \(metadata.family) · \(expected.rawValue) · ready, protected, stopped, no saved profile")
    }
}

@MainActor extension RuntimeActivityChecks {
    static func sharedModels() async throws {
        let target = "/repo/snapshots/revision/actual.gguf"
        let paths: Set<String> = [target, "/repo/draft.gguf", "/repo/mmproj.gguf"]
        var assembly = ["target/actual.gguf": ["path": target], "draft/draft.gguf": ["path": "/repo/draft.gguf"],
                        "target/mmproj.gguf": ["path": "/repo/mmproj.gguf"]]
        precondition(LibraryScanner.singleTarget(assembly, in: paths) == target)
        precondition(LibraryScanner.singleTarget(assembly, in: []) == nil, "Unindexed weights were exposed")
        assembly["target/part2.gguf"] = ["path": "/repo/part2.gguf"]
        precondition(LibraryScanner.singleTarget(assembly, in: paths) == nil, "Partial GGUF group was exposed")
        let app = AppDelegate()
        let rapid = RuntimeInstallation(engine: .rapidMLX, path: "/env", version: nil, executable: "/env/bin/rapid-mlx")
        app.runtimeHub.setInstallations([rapid], native: [:])
        let splash = LibraryInstance(backend: .splash, ref: "Studio/Example:Q4", weightsBytes: 1, files: [:], ggufPath: target)
        precondition(!app.additionalLoadChoices(splash, name: "Example").contains { $0.engine == "Rapid-MLX" })
        let incompatible = LibraryInstance(backend: .mlx, ref: "/local/embedding", weightsBytes: 1, files: [:], rapidCompatible: false)
        precondition(app.additionalLoadChoices(incompatible, name: "Unsupported encoding").isEmpty)
        print("PASS: shared target isolation, missing and split weight refusal, no GGUF offered to Rapid-MLX")

        // Opt in with a real local text snapshot and vendor CLI.
        let env = ProcessInfo.processInfo.environment
        guard let path = env["LOCAL_AI_TEST_RAPID_TEXT"], let cli = env["LOCAL_AI_TEST_RAPID_CLI"] else { return }
        let hub = app.runtimeHub
        let install = RuntimeInstallation(engine: .rapidMLX, path: cli, version: nil, executable: cli)
        hub.setInstallations([install], native: [:])
        let copy = LibraryInstance(backend: .mlx, ref: path, weightsBytes: 1, files: [:])
        let entry = LibraryModel(key: "local-text", name: "Local text", instances: [copy])
        app.model.library = LibrarySnapshot(models: [entry], diskBytes: 1, duplicates: [], freeBytes: 0, scannedAt: Date())
        guard let choice = app.additionalLoadChoices(copy, name: entry.name).first(where: { $0.engine == "Rapid-MLX" }) else {
            throw RuntimeError("No Rapid-MLX choice for local safetensors")
        }
        try choice.perform()
        defer { for (profile, _) in hub.ownedInstances { try? hub.stop(profile.id) } }
        let deadline = ContinuousClock.now + .seconds(65)
        while app.preparingModel || hub.profiles.first.map({ hub.observations[$0.id]?.health != .ready }) == true {
            guard ContinuousClock.now < deadline else { throw RuntimeError("Rapid-MLX readiness timed out") }
            try await Task.sleep(for: .milliseconds(250))
            hub.refresh(visible: true, force: true)
        }
        guard let (profile, _) = hub.ownedInstances.first, let id = hub.observations[profile.id]?.models.first else {
            throw RuntimeError(app.model.operationError ?? "Missing Rapid-MLX model")
        }
        precondition(app.deleteBlocker(copy) != nil && app.liveKeys().contains(entry.key))
        var request = URLRequest(url: profile.endpoint.appendingPathComponent("v1/chat/completions"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["model": id, "max_tokens": 16, "stream": false,
            "messages": [["role": "user", "content": "good morning how are you"]]] as [String: Any])
        let result = try await RuntimeURLSessionTransport().send(request, maximumResponseBytes: 1 << 20)
        guard result.response.statusCode == 200, let data = try JSONSerialization.jsonObject(with: result.data) as? [String: Any],
              let items = data["choices"] as? [[String: Any]], let message = items.first?["message"] as? [String: Any],
              let text = message["content"] as? String, !text.isEmpty else { throw RuntimeError("Rapid-MLX text response failed: HTTP \(result.response.statusCode)") }
        try hub.stop(profile.id)
        while !hub.temporary.isEmpty {
            guard ContinuousClock.now < deadline else { throw RuntimeError("Rapid-MLX did not stop") }
            try await Task.sleep(for: .milliseconds(50))
        }
        precondition(hub.ownedInstances.isEmpty && app.model.activity.items.isEmpty)
        print("PASS: Rapid-MLX served local text, protected and released the cached checkpoint")
    }
}

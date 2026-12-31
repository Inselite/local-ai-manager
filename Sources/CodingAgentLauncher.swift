import AppKit

// Use the login user's normal CLI installations, not an executable found in the project.
enum CodingClient: String, CaseIterable, Sendable {
    case omp = "OMP", pi = "Pi"

    var executable: URL? {
        let name = rawValue.lowercased()
        let paths = ["~/.local/bin", "~/.bun/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        return AppPaths.firstExecutable(paths.map { "\($0)/\(name)" }).map { URL(fileURLWithPath: $0) }
    }
}

enum CodingAgentLauncher {
    private static let state = URL(fileURLWithPath: AppPaths.stateDir).appendingPathComponent("agents/state.json")
    private static var installation: [String: Any]? {
        guard let data = try? Data(contentsOf: state),
              let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              record["owner"] as? String == AppPaths.agentPrefix + ".agents",
              record["offline"] as? Bool == false else { return nil }
        return record
    }

    static var configured: Bool { installation != nil }

    static var automatic: Bool {
        guard let record = installation else { return false }
        return record["catalogSync"] as? Bool == true && record["executable"] as? String == Bundle.main.executableURL?.path
    }

    private static func prepareService(enable: Bool) async throws {
        guard let record = installation else {
            guard enable else { throw RuntimeError("Enable the local provider to continue.") }
            return try await configure()
        }
        guard let executable = Bundle.main.executableURL else { throw RuntimeError("Reinstall Local AI Manager.") }
        let expected = record["binarySHA256"] as? String
        let current = try await Task.detached { try BenchmarkModel.fileDigest(executable) }.value
        if !automatic || expected != current { try await configure() }
    }

    /// Run only the signed bundle's helper. Never inherit a project-specific Ruby or search path.
    static func configure(catalog: [AgentModel]? = nil) async throws {
        try await Task.detached(priority: .utility) {
            guard let helper = Bundle.main.url(forResource: "configure-agents", withExtension: nil) else {
                throw RuntimeError("The agent setup helper is missing. Reinstall Local AI Manager.")
            }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ruby")
            process.arguments = [helper.path, catalog == nil ? "setup" : "sync"]
            process.environment = ["HOME": AppPaths.home, "LANG": "en_US.UTF-8", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
            process.currentDirectoryURL = URL(fileURLWithPath: "/")
            process.standardOutput = FileHandle.nullDevice
            let errors = Pipe()
            process.standardError = errors
            // File input cannot block on pipe capacity or SIGPIPE if setup refuses ownership.
            if let catalog {
                let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                let data = try BenchmarkHistory.encode(catalog)
                try data.write(to: file, options: .withoutOverwriting)
                defer { try? FileManager.default.removeItem(at: file) }
                process.standardInput = try FileHandle(forReadingFrom: file)
            } else { process.standardInput = FileHandle.nullDevice }
            try process.run()
            let diagnostics = errors.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                let message = String(decoding: diagnostics, as: UTF8.self).split(separator: "\n")
                    .first(where: { $0.hasPrefix("configure-agents: ") })
                throw RuntimeError(message.map { String($0.dropFirst("configure-agents: ".count)) } ?? "Couldn’t update the OMP and Pi providers. Check your installation and model configuration.")
            }
        }.value
    }

    private static func refresh() async throws -> Set<String> {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:11481/v1/refresh")!, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("{}".utf8)
        let response = try await RuntimeURLSessionTransport().send(request, maximumResponseBytes: 2 << 20)
        struct Catalog: Decodable { struct Model: Decodable { let id: String }; let data: [Model] }
        guard response.response.statusCode == 200 else {
            throw RuntimeError("Can’t refresh the local models. Check that the login service and both managed provider entries are intact.")
        }
        return Set(try JSONDecoder().decode(Catalog.self, from: response.data).data.map(\.id))
    }

    static func command(executable: URL, project: String, modelID: String, thinking: BenchmarkSuite.Thinking) throws -> String {
        let folder = AppPaths.expand(project)
        var directory: ObjCBool = false
        guard folder.hasPrefix("/"), !folder.utf8.contains(0),
              FileManager.default.fileExists(atPath: folder, isDirectory: &directory), directory.boolValue,
              FileManager.default.isExecutableFile(atPath: folder) else {
            throw RuntimeError("Choose an accessible project folder on this Mac.")
        }
        let arguments = [executable.path, "--offline", "--model", "local-ai/" + modelID, "--thinking", thinking.rawValue]
        let bin = executable.deletingLastPathComponent().path
        return """
        #!/bin/sh
        /bin/rm -f -- "$0"
        cd \(AppPaths.shellQuote(folder)) || exit 1
        export PATH=\(AppPaths.shellQuote(bin)):/opt/homebrew/bin:/usr/local/bin:"$PATH"
        exec \(arguments.map(AppPaths.shellQuote).joined(separator: " "))

        """
    }

    @MainActor static func open(client: CodingClient, model: AgentModel, project: String,
                                thinking: BenchmarkSuite.Thinking, enable: Bool) async throws {
        guard !LibraryStore.readOnly else { throw RuntimeError("This instance is read-only.") }
        guard let executable = client.executable else { throw RuntimeError("Install the \(client.rawValue) command first.") }
        let script = try command(executable: executable, project: project, modelID: model.id, thinking: model.reasoning ? thinking : .off)
        guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else {
            throw RuntimeError("Terminal is unavailable on this Mac.")
        }
        try await apply(model, enable: enable)
        try Task.checkCancellation()
        try await openTerminal(script: script, terminal: terminal)
    }

    static func apply(_ model: AgentModel, enable: Bool) async throws {
        guard !LibraryStore.readOnly else { throw RuntimeError("This instance is read-only.") }
        try await prepareService(enable: enable)
        let previous = try AgentChoice.read()[model.key] ?? AgentChoice()
        try model.choice.save(key: model.key)
        do {
            try await waitForModel(model.id)
        } catch {
            if previous != model.choice {
                try previous.save(key: model.key)
                _ = try? await refresh()
            }
            throw error
        }
    }

    private static func waitForModel(_ id: String) async throws {
        // A newly bootstrapped login job may still be scanning the library.
        let deadline = ContinuousClock.now.advanced(by: .seconds(12))
        while true {
            do {
                let ids = try await refresh()
                guard ids.contains(id) else { throw RuntimeError("The selected model or preset changed. Refresh and select it again.") }
                break
            } catch let error as URLError where error.code == .cannotConnectToHost && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    @MainActor private static func openTerminal(script: String, terminal: URL) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("Local-AI-\(UUID().uuidString).command")
        try Data(script.utf8).write(to: file, options: .withoutOverwriting)
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            _ = try await NSWorkspace.shared.open([file], withApplicationAt: terminal, configuration: .init())
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }
}

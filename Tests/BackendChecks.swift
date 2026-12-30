import AppKit
import Foundation

/// Suspend responses until a test explicitly delivers them. No network requests,
/// no clocks and no assumptions about the order of the executor's callbacks.
private actor DelayedRuntime: RuntimeService {
    var polls = 0
    private var responses: [Int: CheckedContinuation<RuntimeObservation, Never>] = [:]
    private var pending: CheckedContinuation<Void, Never>?
    var loading: Bool { pending != nil }
    func observe(_ profile: RuntimeProfile) async -> RuntimeObservation {
        polls += 1
        return await withCheckedContinuation { responses[polls] = $0 }
    }
    func complete(_ number: Int, _ observation: RuntimeObservation) {
        responses.removeValue(forKey: number)?.resume(returning: observation)
    }
    func load(_ model: String, on profile: RuntimeProfile) async throws {
        await withCheckedContinuation { pending = $0 }
        try Task.checkCancellation()
    }
    func unload(_ instance: String, on profile: RuntimeProfile) async throws {
        throw RuntimeError("Unexpected unload")
    }
    func finishLoad() { pending?.resume(); pending = nil }
}

@MainActor enum BackendChecks {
    static func rejects(_ action: () throws -> Void) {
        do { try action(); preconditionFailure("Expected the operation to be blocked") } catch {}
    }

    static func run(home: String, app: AppDelegate) throws {
        let model = app.model
        let journalURL = URL(fileURLWithPath: home + "/work.json")
        var journal = OperationJournal(file: journalURL)
        try journal.record(["model removal"])
        var relaunched = OperationJournal(file: journalURL)
        let interrupted = try relaunched.recover()
        let repeated = try relaunched.recover()
        precondition(interrupted == ["model removal"] && repeated.isEmpty)
        try relaunched.record(["server operation"])
        try relaunched.record([])
        precondition(!FileManager.default.fileExists(atPath: journalURL.path))
        let instances = [8011, 8012].map { port in
            MlxServerState(name: "Same weights", port: port, binary: "mlx_lm.server", args: ["--model", "Studio/Shared"], running: true, pid: port + 1000)
        }
        model.mlxServers = instances
        app.trackSessions()
        precondition(app.sessions.count == 2 && app.liveKeys().contains("studio/shared"))
        model.mlxServers = []
        app.sessions.removeAll()
        let a = HFJob(target: .mlx, model: "A/one", status: "Starting")
        let b = HFJob(target: .ollama, model: "B/two", status: "Downloading")
        let retry = HFJob(target: .mlx, model: "A/one", status: "Retry")
        precondition(model.jobs.begin(a) && model.jobs.begin(b) && !model.jobs.begin(retry))
        precondition(app.engineBlocker(.mlx, removing: true) != nil && app.engineBlocker(.ollama, removing: false) != nil)
        precondition(model.startBlocker(.splash) == nil && model.startBlocker(.mlx) != nil)
        app.cancelHFJob(a.id)
        precondition(model.jobs.active(.ollama)?.id == b.id && model.jobs.begin(retry))
        precondition(!model.jobs.update(a.id) { $0.done = true })
        app.cancelHFJob(a.id)
        precondition(model.jobs.active(.mlx)?.id == retry.id)
        app.cancelHFJob(retry.id)
        app.cancelHFJob(b.id)
        model.reservedMlxPort = 8080
        precondition(app.portBlocker(8080, for: .splash) != nil && app.portBlocker(8081, for: .splash) == nil)
        model.reservedMlxPort = nil
        let server = RuntimeProfile(id: "Mac", engine: .basalt, endpoint: URL(string: "http://127.0.0.1:8080")!, model: "Studio/Small")
        let duplicate = RuntimeProfile(id: "Strata", engine: .strata, endpoint: URL(string: "http://localhost:8080/")!)
        rejects { try RuntimeProfiles.validate([server, duplicate]) }
        rejects { try RuntimeProfiles.validate([server, server]) }
        let remote = RuntimeProfile(id: "Lab", engine: .llamaCPP, endpoint: URL(string: "https://example.invalid")!, executable: "/usr/local/bin/llama-server")
        rejects { try RuntimeProfiles.validate([remote]) }
        let file = app.runtimeHub.file
        try JSONEncoder().encode([server]).write(to: file.url)
        try app.runtimeHub.reload()
        let menu = app.runtimeMenu()
        let choices = menu.items.first { $0.title.hasPrefix("Mac ·") }?.submenu?.items.map(\.title) ?? []
        precondition(choices.contains { $0.contains("Basalt") } && !choices.contains("Stop"))
        let modelCopy = LibraryInstance(backend: .mlx, ref: "/cache/snap", repo: "Studio/Small", repoDir: "/cache", weightsBytes: 0, files: [:])
        precondition(app.deleteBlocker(modelCopy) != nil)
        rejects { try LibraryScanner.checkRuntimeReferences([modelCopy], file: file) }
        try Data("[broken".utf8).write(to: file.url)
        rejects { try app.runtimeHub.reload() }
        precondition(app.runtimeHub.profiles == [server] && app.runtimeHub.configurationError != nil)
        try Data("[]".utf8).write(to: file.url)
        try app.runtimeHub.reload()
        let before = LibraryInstance(backend: .splash, ref: "old", weightsBytes: 100, files: [:], assembly: "/first", links: ["current"])
        let after = LibraryInstance(backend: .splash, ref: "new", weightsBytes: 100, files: [:], assembly: "/second", links: ["current"])
        let removal = StoreRemoval(installs: [before], entries: [])
        rejects { try removal.validate(installs: [after], entries: []) }
        rejects { try LibraryScanner.verifySharedFiles(targets: [before], removing: []) }
        print("PASS: parallel downloads, generation isolation, maintenance interlocks, port collisions, stale removal, saved profile protection")
    }

    private static func waitFor(_ condition: () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(3)
        while !(await condition()) {
            guard Date() < deadline else { throw RuntimeError("Backend state transition timed out") }
            await Task.yield()
        }
    }

    static func checkPolling(home: String) async throws {
        let file = RuntimeProfiles(url: URL(fileURLWithPath: home + "/profile-checks.json"))
        let client = DelayedRuntime()
        let hub = RuntimeHub(file: file, client: client)
        let old = RuntimeProfile(id: "Local", engine: .openAI, endpoint: URL(string: "http://127.0.0.1:9011")!)
        let new = RuntimeProfile(id: "Local", engine: .lmStudio, endpoint: URL(string: "http://127.0.0.1:9012")!)
        try JSONEncoder().encode([old]).write(to: file.url)
        try hub.reload()
        hub.refresh(visible: true)
        hub.refresh(visible: true, force: true)
        try await waitFor { await client.polls == 1 }
        try JSONEncoder().encode([new]).write(to: file.url)
        try hub.reload()
        hub.refresh(visible: true)
        try await waitFor { await client.polls == 2 }
        await client.complete(2, .init(health: .ready, models: ["new"]))
        try await waitFor { hub.observations["Local"]?.models == ["new"] }
        await client.complete(1, .init(health: .ready, models: ["old"]))
        await Task.yield()
        precondition(hub.observations["Local"]?.models == ["new"])
        precondition(!hub.actions(for: new).contains(.stop) && hub.actions(for: old).isEmpty)
        rejects { try hub.stop("Local") }
        rejects { try hub.perform(.load, model: "missing", on: new) }
        try hub.perform(.load, model: "new", on: new)
        try await waitFor { await client.loading }
        rejects { try hub.perform(.load, model: "new", on: new) }
        try Data("[]".utf8).write(to: file.url)
        rejects { try hub.reload() }
        hub.cancelRequest(new.id)
        await client.finishLoad()
        try await waitFor { await client.polls == 3 }
        await client.complete(3, .init(health: .ready, models: ["new"], loaded: ["new:instance-1"]))
        try await waitFor { hub.observations["Local"]?.loaded == ["new:instance-1"] }
        precondition(!hub.busyLocally)
        try hub.reload()
        precondition(hub.observations.isEmpty && hub.profiles.isEmpty)
        print("PASS: single-flight refresh, stale responses, external ownership, cancellation reconciliation, profile reload")
    }
}

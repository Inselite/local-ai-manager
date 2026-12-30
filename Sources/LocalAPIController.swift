import Foundation

/// Owns only the in-process listener and the private model child launched by its session.
@MainActor final class LocalAPIController {
    enum Phase { case stopped, starting, listening, stopping }

    struct Loaded: Equatable, Sendable {
        let name: String
        let digest: String
        let engine: RuntimeID
        let context: Int
        let memoryBytes: UInt64?
        let privatePort: Int
        let token: UUID
    }

    var changed: (() -> Void)?
    private(set) var phase: Phase = .stopped
    private(set) var port = 11480
    private(set) var busy = false
    private(set) var error: String?
    private(set) var model: Loaded?
    private(set) var manual: ModelEnhancement?
    private var launchError: String?

    private let history: BenchmarkHistory
    private var session: ServingSession?
    private var listenerTask: Task<Void, Never>?
    private var commandTask: Task<Void, Never>?
    private var commandToken: UUID?
    private var generation = UUID()
    private var revision: UInt64 = 0
    private var pendingLoad: ServingSelection?

    init(history: BenchmarkHistory) { self.history = history }

    deinit { listenerTask?.cancel(); commandTask?.cancel() }

    /// Listening is lazy: no benchmark lease or model is acquired until a load or chat request.
    func start(port: Int, selection: ServingSelection) throws {
        try begin(port: port, selection: selection, warm: false)
    }

    func load(_ selection: ServingSelection, plan: BenchmarkCommand.Plan? = nil) throws {
        guard manual == nil, plan == nil || phase == .stopped else {
            throw RuntimeError("Stop the local API before switching to or from a custom configuration.")
        }
        switch phase {
        case .stopped:
            try begin(port: port, selection: selection, warm: true, plan: plan)
        case .starting:
            guard pendingLoad == nil else { throw RuntimeError("A model load is already pending.") }
            pendingLoad = selection
        case .listening:
            guard !busy, let session else { throw RuntimeError("A session operation is already in progress.") }
            perform(session: session) { try await session.load(selection) }
        case .stopping:
            throw RuntimeError("Wait for the local API to finish stopping.")
        }
    }

    func stop() {
        guard phase != .stopped, phase != .stopping else { return }
        phase = .stopping
        busy = true
        pendingLoad = nil
        commandTask?.cancel()
        listenerTask?.cancel()
        changed?()
    }

    func unload(token: UUID) throws {
        guard phase == .listening, !busy, let session else {
            throw RuntimeError("Wait for the local API to finish its current operation.")
        }
        guard model?.token == token else { throw RuntimeError("The loaded model changed. Refresh before unloading.") }
        perform(session: session) { try await session.unload(token: token) }
    }

    func cancelRequest() {
        if manual != nil && phase == .starting { stop(); return }
        pendingLoad = nil
        commandTask?.cancel()
        guard let session, phase == .starting || phase == .listening else { return }
        Task { await session.cancelRequest() }
    }

    private func begin(port: Int, selection: ServingSelection, warm: Bool, plan: BenchmarkCommand.Plan? = nil) throws {
        guard phase == .stopped else { throw RuntimeError("Stop the local API before starting another listener.") }
        guard (1024...65535).contains(port) else { throw RuntimeError("Choose a loopback port 1024–65535.") }
        let generation = UUID()
        self.generation = generation
        revision = 0
        self.port = port
        error = nil
        model = nil
        launchError = nil
        manual = plan?.settings.enhancement
        pendingLoad = warm ? selection : nil
        phase = .starting
        busy = true
        let session = ServingSession(selection: selection, idle: .seconds(300), history: history, manualPlan: plan) { [weak self] state in
            Task { @MainActor [weak self] in self?.receive(state, generation: generation) }
        }
        self.session = session
        listenerTask = Task { [weak self] in
            var failure: String?
            do {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { [weak self] in
                        try await ServingHTTP.run(port: port, ready: { [weak self] in
                            await self?.listening(generation: generation)
                        }) { method, path, body, output in
                            try await session.handle(method, path, body, output: output)
                        }
                    }
                    group.addTask {
                        while true {
                            try await Task.sleep(for: .seconds(1))
                            await session.maintain()
                        }
                    }
                    defer { group.cancelAll() }
                    _ = try await group.next()
                }
            } catch {
                if !Task.isCancelled, !(error is CancellationError) { failure = error.localizedDescription }
            }
            await session.shutdown()
            self?.finished(generation: generation, failure: failure)
        }
        changed?()
    }

    private func listening(generation: UUID) {
        guard self.generation == generation, phase == .starting else { return }
        phase = .listening
        busy = false
        if let selection = pendingLoad, let session {
            pendingLoad = nil
            perform(session: session) { try await session.load(selection) }
        } else { changed?() }
    }

    private func receive(_ state: ServingSession.State, generation: UUID) {
        guard self.generation == generation, phase == .listening, state.revision >= revision else { return }
        revision = state.revision
        busy = state.busy || commandTask != nil
        error = state.error
        model = state.model.map {
            Loaded(name: $0.name, digest: $0.digest, engine: $0.engine, context: $0.context,
                   memoryBytes: $0.memoryBytes, privatePort: $0.privatePort, token: $0.token)
        }
        if manual != nil, !busy, model == nil {
            launchError = state.error
            stop()
            return
        }
        changed?()
    }

    private func perform(session: ServingSession, work: @escaping @Sendable () async throws -> Void) {
        let generation = generation
        let token = UUID()
        commandToken = token
        busy = true
        error = nil
        commandTask = Task { [weak self] in
            guard let self, self.generation == generation, self.phase == .listening else { return }
            var failure: String?
            do { try Task.checkCancellation(); try await work() }
            catch { if !(error is CancellationError) { failure = error.localizedDescription } }
            let state = await session.snapshot()
            guard self.generation == generation, self.phase == .listening, self.commandToken == token else { return }
            self.commandTask = nil
            self.commandToken = nil
            self.receive(state, generation: generation)
            if let failure, self.generation == generation, self.phase == .listening {
                self.error = failure
                self.changed?()
            }
        }
        changed?()
    }

    private func finished(generation: UUID, failure: String?) {
        guard self.generation == generation else { return }
        listenerTask = nil
        commandTask = nil
        commandToken = nil
        session = nil
        pendingLoad = nil
        model = nil
        manual = nil
        busy = false
        phase = .stopped
        // A clean stop ends the session, including its last request error.
        // A failed bind still needs to explain why no listener is available.
        error = failure ?? launchError
        changed?()
    }
}

import Foundation

@MainActor enum EngineUpdateChecks {
    static func run(home: String) throws {
        let suite = "automatic-updates-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let scheduler = AutomaticEngineUpdates(defaults: defaults)
        let now = Date(timeIntervalSince1970: 10_000)
        let ollama = EngineState(kind: .ollama, installed: true, method: .app, version: "1.0", root: "/Applications/Ollama.app", latest: "1.1")
        let mlx = EngineState(kind: .mlx, installed: true, method: .venv, version: "2.0", root: home + "/venv",
                              packages: ["mlx-lm": "2.0", "mlx": "1.9"], latestPackages: ["mlx-lm": "2.1", "mlx": "1.9"])
        let states: [EngineKind: EngineState] = [.ollama: ollama, .mlx: mlx]
        let fresh = EngineUpdateCheck(releases: ["Ollama": "1.1"], packages: mlx.latestPackages)
        scheduler.receive(fresh, scanned: states, now: now)
        precondition(!scheduler.due(now: now), "An engine updated without consent")
        scheduler.setEnabled(true, for: ollama)
        scheduler.setEnabled(true, for: mlx)
        var changed = mlx
        changed.root = home + "/other"
        precondition(!scheduler.isEnabled(changed), "Approval followed a different Python environment")
        changed.method = .other
        precondition(AutomaticEngineUpdate(changed, check: fresh) == nil)
        var unsafe = ollama
        unsafe.latest = "1.2-rc.1"
        precondition(AutomaticEngineUpdate(unsafe, check: .init(releases: ["Ollama": unsafe.latest!])) == nil)
        var missing = ollama
        missing.installed = false
        precondition(AutomaticEngineUpdate(missing, check: fresh) == nil)
        scheduler.receive(.init(packages: ["mlx-lm": "2.1"]), scanned: states, now: now)
        precondition(scheduler.pending.isEmpty, "Cached release or partial PyPI check started an update")
        scheduler.receive(fresh, scanned: states, now: now)
        precondition(scheduler.due(now: now))
        precondition(scheduler.next(in: states, blocked: { _ in true }) == nil)
        precondition(!scheduler.due(now: now.addingTimeInterval(3)))
        precondition(scheduler.due(now: now.addingTimeInterval(61)))
        let plan = scheduler.next(in: states, blocked: { $0 == .ollama })!
        precondition(plan.kind == .mlx && plan.command.arguments == [home + "/venv/bin", "mlx-lm==2.1"])
        let history = BenchmarkHistory(directory: URL(fileURLWithPath: home + "/update-lock"))
        scheduler.started(plan, lease: try history.claim())
        BackendChecks.rejects { _ = try history.claim() }
        precondition(scheduler.next(in: states, blocked: { _ in false }) == nil)
        let restarted = AutomaticEngineUpdates(defaults: defaults)
        restarted.receive(fresh, scanned: states, now: now)
        precondition(restarted.pending[.mlx] == nil && restarted.pending[.ollama] != nil, "Interrupted job replayed or another engine lost consent")
        scheduler.finished(.mlx, success: false)
        scheduler.receive(fresh, scanned: states, now: now)
        precondition(scheduler.pending[.mlx] == nil, "Failed update repeated")
        let next = scheduler.next(in: states, blocked: { _ in false })!
        scheduler.started(next, lease: try history.claim())
        scheduler.finished(.ollama, success: false, deferred: true)
        precondition(scheduler.next(in: states, blocked: { _ in false }) == next, "Idle race lost the update")
        scheduler.setEnabled(false, for: ollama)
        precondition(scheduler.pending.isEmpty && !AutomaticEngineUpdates(defaults: defaults).isEnabled(ollama))
        scheduler.setEnabled(true, for: ollama)
        scheduler.receive(fresh, scanned: states, now: now)
        precondition(!scheduler.due(now: now.addingTimeInterval(43_200)), "Expired update started")
        scheduler.receive(fresh, scanned: states, now: now)
        var replaced = ollama
        replaced.version = "1.1"
        precondition(scheduler.next(in: [.ollama: replaced], blocked: { _ in false }) == nil && next.reachedTarget(in: replaced))
        var checkout = EngineState(kind: .splish, installed: true, method: .git, version: "1234567", root: home + "/checkout", behind: 2, latest: "abcdef0")
        let sha = "abcdef0" + String(repeating: "1", count: 33)
        let fetched = EngineUpdateCheck(splishCommit: sha)
        precondition(AutomaticEngineUpdate(checkout, check: .init()) == nil, "Stale upstream counted as fetched")
        let revision = AutomaticEngineUpdate(checkout, check: fetched)!
        checkout.latest = "123abcd"
        precondition(!revision.matches(checkout) && revision.command.arguments.last == sha)
        for script in [EngineScripts.ollamaApp, EngineScripts.splashRelease, EngineScripts.splishUpdate, EngineScripts.mlxUpdate, EngineScripts.brew] {
            let shell = Process()
            shell.executableURL = URL(fileURLWithPath: "/bin/sh")
            shell.arguments = ["-n", "-c", EngineScripts.automaticGuard + "\n" + script]
            try shell.run()
            shell.waitUntilExit()
            precondition(shell.terminationStatus == 0, "Invalid engine updater script")
        }
        print("PASS: opt-in updates, replacement and stale checks, idle deferral, inference lock, interruption and failure suppression, updater shell syntax")
    }
}

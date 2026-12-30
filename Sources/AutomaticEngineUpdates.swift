import Foundation

/// Only answers from one completed check are eligible for unattended installation.
/// Cached metadata remains useful for display, never as an instruction to update.
struct EngineUpdateCheck {
    var releases: [String: String] = [:]
    var packages: [String: String] = [:]
    var splishCommit: String?
}

extension EngineState {
    /// Consent follows the selected installation, not a newly discovered checkout
    /// or Python environment. Release directories and Cellar versions rotate.
    var updateLocation: String? {
        guard managed, let root, root.hasPrefix("/") else { return nil }
        switch (kind, method) {
        case (.ollama, .app): return EngineScanner.ollamaApps.contains(root) ? root : nil
        case (.splash, .release):
            guard let version, root == "\(AppPaths.home)/splash-\(version)",
                  AppDelegate.splashCLI == "\(AppPaths.home)/.local/bin/splash" else { return nil }
            return AppDelegate.splashCLI
        case (.ollama, .homebrew), (.splash, .homebrew):
            let cellar = (root as NSString).deletingLastPathComponent
            let name = kind.rawValue.lowercased()
            return ["/opt/homebrew/Cellar/\(name)", "/usr/local/Cellar/\(name)"].contains(cellar) ? cellar : nil
        case (.splish, .git), (.mlx, .venv): return root
        default: return nil
        }
    }
}

struct AutomaticEngineUpdate: Equatable {
    let kind: EngineKind
    let location: String
    let root: String
    let installed: String
    let target: String
    let packages: [String: String]
    let upgrades: [String: String]
    let method: EngineState.Method

    private static func stable(_ value: String) -> Bool {
        value.range(of: #"\A[0-9]+(\.[0-9]+){1,3}\z"#, options: .regularExpression) != nil
    }

    init?(_ state: EngineState, check: EngineUpdateCheck) {
        guard let location = state.updateLocation, let root = state.root, let installed = state.version,
              state.updateAvailable else { return nil }
        kind = state.kind
        method = state.method
        self.location = location
        self.root = root
        self.installed = installed
        packages = state.packages
        switch state.kind {
        case .ollama, .splash:
            guard let release = check.releases[state.kind.rawValue], state.latest == release,
                  Self.stable(release), Self.stable(installed) else { return nil }
            upgrades = [:]
            target = release
        case .mlx:
            let changes = state.newerPackages
            guard !changes.isEmpty, packages.allSatisfy({ name, version in
                ["mlx-lm", "mlx-vlm", "mlx"].contains(name) && Self.stable(version) &&
                    check.packages[name] != nil && check.packages[name] == state.latestPackages[name]
            }), changes.values.allSatisfy(Self.stable) else { return nil }
            upgrades = changes
            target = changes.map { "\($0.key)==\($0.value)" }.sorted().joined(separator: " ")
        case .splish:
            guard let sha = check.splishCommit, sha.count == 40, sha.allSatisfy({ $0.isASCII && $0.isHexDigit }),
                  let latest = state.latest, latest.count >= 4, sha.hasPrefix(latest), !installed.isEmpty else { return nil }
            upgrades = [:]
            target = sha
        }
    }

    func matches(_ state: EngineState) -> Bool {
        guard state.kind == kind, state.method == method, state.updateLocation == location,
              state.root == root, state.version == installed, state.packages == packages,
              state.updateAvailable else { return false }
        switch kind {
        case .mlx: return state.newerPackages == upgrades
        case .splish: return state.latest.map { !$0.isEmpty && target.hasPrefix($0) } == true
        case .ollama, .splash: return state.latest == target
        }
    }

    func reachedTarget(in state: EngineState) -> Bool {
        guard state.updateLocation == location, let version = state.version else { return false }
        switch kind {
        case .ollama, .splash: return !EngineScanner.isNewer(target, than: version)
        case .splish: return !version.isEmpty && target.hasPrefix(version)
        case .mlx:
            return upgrades.allSatisfy { state.packages[$0.key] == $0.value }
        }
    }

    /// Reuse the manual updater's signature, checksum, rollback and package-manager paths.
    var command: (script: String, arguments: [String]) {
        if method == .homebrew {
            return (EngineScripts.brew, ["upgrade", kind == .ollama ? "ollama" : "incoai/tap/splash"])
        }
        switch kind {
        case .ollama: return (EngineScripts.ollamaApp, [target, root, EngineScanner.ollamaTeam])
        case .splash: return (EngineScripts.splashRelease, [target, location])
        case .mlx: return (EngineScripts.mlxUpdate, [root + "/bin"] + target.components(separatedBy: " "))
        case .splish: return (EngineScripts.splishUpdate, [root, target])
        }
    }
}

@MainActor final class AutomaticEngineUpdates {
    private let defaults: UserDefaults
    private var enabled: [String: String]
    private var attempts: [String: String]
    private(set) var pending: [EngineKind: AutomaticEngineUpdate] = [:]
    private var expires = Date.distantPast
    private var nextAttempt = Date.distantPast
    private var lease: FileHandle?
    private(set) var active: AutomaticEngineUpdate?
    private static let preference = "automaticEngineUpdates"
    private static let attempted = "automaticEngineUpdateAttempts"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        enabled = defaults.dictionary(forKey: Self.preference) as? [String: String] ?? [:]
        attempts = defaults.dictionary(forKey: Self.attempted) as? [String: String] ?? [:]
    }

    func isEnabled(_ state: EngineState) -> Bool {
        guard let location = state.updateLocation else { return false }
        return enabled[state.kind.rawValue] == location
    }

    func setEnabled(_ on: Bool, for state: EngineState) {
        guard active?.kind != state.kind else { return }
        let key = state.kind.rawValue
        let value = on ? state.updateLocation : nil
        guard enabled[key] != value else { return }
        enabled[key] = value
        defaults.set(enabled, forKey: Self.preference)
        pending[state.kind] = nil
        attempts[key] = nil
        defaults.set(attempts, forKey: Self.attempted)
    }

    func status(for state: EngineState) -> String? {
        guard isEnabled(state) else { return nil }
        if pending[state.kind] != nil {
            return "Queued for automatic update"
        }
        if attempts[state.kind.rawValue] != nil && state.updateAvailable && active?.kind != state.kind {
            return "Auto-update paused · update manually"
        }
        return "Auto-update on"
    }

    func receive(_ check: EngineUpdateCheck, scanned: [EngineKind: EngineState], now: Date = Date()) {
        pending.removeAll()
        for state in scanned.values where isEnabled(state) {
            guard let update = AutomaticEngineUpdate(state, check: check),
                  attempts[state.kind.rawValue] != update.target, active?.kind != state.kind else { continue }
            pending[state.kind] = update
        }
        expires = now.addingTimeInterval(12 * 3600)
        nextAttempt = now
    }

    func retryWhenReady() { nextAttempt = .distantPast }

    func due(now: Date) -> Bool {
        guard !pending.isEmpty, active == nil, now >= nextAttempt else { return false }
        if now >= expires { pending.removeAll(); return false }
        nextAttempt = now.addingTimeInterval(60)
        return true
    }

    func next(in states: [EngineKind: EngineState], blocked: (EngineKind) -> Bool) -> AutomaticEngineUpdate? {
        guard active == nil else { return nil }
        for kind in EngineKind.allCases {
            guard let plan = pending[kind] else { continue }
            guard let state = states[kind], isEnabled(state), plan.matches(state) else {
                pending[kind] = nil
                continue
            }
            if !blocked(kind) { return plan }
        }
        return nil
    }

    /// Persist before spawning. A failed or interrupted update is never replayed
    /// for the same target on relaunch. Manual Update remains available.
    func started(_ plan: AutomaticEngineUpdate, lease: FileHandle) {
        active = plan
        self.lease = lease
        pending[plan.kind] = nil
        attempts[plan.kind.rawValue] = plan.target
        defaults.set(attempts, forKey: Self.attempted)
    }

    func finished(_ kind: EngineKind, success: Bool, deferred: Bool = false) {
        guard let plan = active, plan.kind == kind else { return }
        try? lease?.close()
        lease = nil
        active = nil
        if success || deferred {
            attempts[kind.rawValue] = nil
            defaults.set(attempts, forKey: Self.attempted)
        }
        if deferred && enabled[kind.rawValue] == plan.location { pending[kind] = plan }
    }
}

@MainActor extension AppDelegate {
    /// Recheck the local installation after a wait. All engines share the
    /// existing clock and the inference lease.
    func processAutomaticUpdates(now: Date = Date()) {
        guard !LibraryStore.readOnly, canMaintainAutomatically, !model.engineChecking, !engineScanInFlight,
              automaticUpdates.due(now: now), !model.jobs.busy, model.pendingLoads.isEmpty,
              model.pendingSplashStart == nil, !preparingModel, runtimeHub.configurationError == nil,
              !model.engineJobs.values.contains(where: { !$0.failed }),
              let plan = automaticUpdates.next(in: model.engines, blocked: { kind in
                  self.model.engineJobs[kind] != nil || self.engineBlocker(kind, removing: false) != nil ||
                      self.engineUse(kind).running || (kind == .ollama && !self.model.loaded.isEmpty)
              }) else { return }
        if let scanned = model.enginesScannedAt, now.timeIntervalSince(scanned) < 30 {
            let command = plan.command
            runEngineScript(plan.kind, action: "Auto-updating", script: command.script,
                            args: command.arguments, automatic: plan)
        } else {
            rescanEngines { [weak self] in
                self?.automaticUpdates.retryWhenReady()
                self?.processAutomaticUpdates()
            }
        }
    }
}

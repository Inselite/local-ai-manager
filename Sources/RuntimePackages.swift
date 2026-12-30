import AppKit

/// Install and remove only the app's two verified pins. External installations
/// are inventory items; finding one does not confer permission to maintain it.
@MainActor extension AppDelegate {
    func packageBlocker(_ build: LlamaBuild, removing: Bool) -> String? {
        if let job = model.tuningJob { return "\(job) — wait for it to finish." }
        if packageOperation != nil { return "A llama.cpp change is already in progress." }
        if preparingModel { return "Wait for the model launch check to finish." }
        if localAPI.phase != .stopped { return "Stop the local API before changing runtime installations." }
        if model.deleting || model.jobs.busy || runtimeHub.busyLocally || model.engineJobs.values.contains(where: { !$0.failed }) {
            return "Wait for the current operation to finish."
        }
        if removing {
            let folder = build.location(URL(fileURLWithPath: AppPaths.stateDir)).resolvingSymlinksInPath().path
            if runtimeHub.profiles.contains(where: { profile in
                guard let executable = profile.executable else { return false }
                return URL(fileURLWithPath: AppPaths.expand(executable)).resolvingSymlinksInPath().path.hasPrefix(folder + "/")
            }) { return "A server profile uses this package. Update the profile first." }
        }
        return nil
    }

    func confirmPackageChange(_ build: LlamaBuild, removing: Bool, window: NSWindow) {
        guard packageBlocker(build, removing: removing) == nil else { return }
        let alert = NSAlert()
        let name = build == .standard ? "llama.cpp" : "llama.cpp for Dory2"
        alert.messageText = removing ? "Move \(name) \(build.version) to the Trash?" : "Install \(name) \(build.version)?"
        if removing {
            alert.informativeText = "Only this managed package will be moved. Models, history and other engines stay on your Mac."
        } else {
            alert.informativeText = build == .standard
                ? "Download and verify the pinned Apple silicon release from GitHub. This won’t replace existing installations."
                : "Download the pinned Dory2 source from GitHub and compile it with Metal support. Requires CMake and Xcode Command Line Tools. This can take several minutes."
        }
        alert.addButton(withTitle: "Cancel")
        let action = alert.addButton(withTitle: removing ? "Move to Trash" : "Install")
        action.hasDestructiveAction = removing
        alert.beginSheetModal(for: window) { [weak self] reply in
            guard let self, reply == .alertSecondButtonReturn else { return }
            if let reason = self.packageBlocker(build, removing: removing) {
                self.model.operationError = reason
                self.pushUpdate()
                return
            }
            self.packageOperation = build
            self.pushUpdate()
            let history = BenchmarkHistory(directory: URL(fileURLWithPath: AppPaths.stateDir))
            Task {
                do { _ = try await LlamaBuild.command([removing ? "remove" : "install", build.rawValue], history: history) }
                catch { self.model.operationError = error.localizedDescription }
                self.rescanEngines { [weak self] in
                    self?.packageOperation = nil
                    self?.pushUpdate()
                }
            }
        }
    }
}

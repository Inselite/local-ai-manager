import AppKit

@MainActor extension AppDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if model.tuningJob != nil {
            let alert = NSAlert()
            alert.messageText = "An enhancement operation is running"
            alert.informativeText = "Cancel it in Enhancements or wait for it to finish before quitting."
            alert.runModal()
            return .terminateCancel
        }
        if let update = automaticUpdates.active {
            let alert = NSAlert()
            alert.messageText = "Updating \(update.kind.rawValue)"
            alert.informativeText = "Wait for the engine update to finish before quitting Local AI Manager."
            alert.runModal()
            return .terminateCancel
        }
        for (profile, _) in runtimeHub.ownedInstances { try? runtimeHub.stop(profile.id) }
        guard localAPI.phase != .stopped else { return .terminateNow }
        terminatingAPI = true
        localAPI.stop()
        return .terminateLater
    }

    func requestLocalAPI(selection: ServingSelection, warm: Bool, port: Int, plan: BenchmarkCommand.Plan? = nil) throws {
        guard model.tuningJob == nil else { throw RuntimeError("Finish the enhancement operation first.") }
        guard !preparingModel, !model.deleting, packageOperation == nil, !model.engineJobs.values.contains(where: { !$0.failed }),
              !runtimeHub.busyLocally else { throw RuntimeError("Wait for the current operation to finish.") }
        if localAPI.phase == .stopped {
            if let reason = portBlocker(port, for: nil) { throw RuntimeError(reason) }
            guard !runtimeHub.profiles.contains(where: { $0.isLocal && $0.port == port }) else {
                throw RuntimeError("Port \(port) belongs to a server profile. Choose a different port.")
            }
        }
        if warm { try localAPI.load(selection, plan: plan) }
        else { try localAPI.start(port: port, selection: selection) }
    }

    func toggleLocalAPI(in window: NSWindow) {
        let alert = NSAlert()
        let start = localAPI.phase == .stopped
        alert.messageText = start ? "Start Local API?" : "Stop Local API?"
        alert.informativeText = start
            ? "Only on this Mac. Any local process can send requests without a password. The first request loads an eligible model for everyday use. Idle models unload after five minutes."
            : "Requests will be cancelled and the API’s model unloaded. Other servers will keep running."
        let field = NSTextField(string: String(localAPI.port))
        if start {
            field.setAccessibilityLabel("Local API port")
            let label = NSTextField(labelWithString: "Port")
            let stack = NSStackView(views: [label, field])
            stack.alignment = .centerY
            stack.distribution = .fill
            stack.spacing = 10
            label.setContentHuggingPriority(.required, for: .horizontal)
            field.widthAnchor.constraint(greaterThanOrEqualToConstant: 100).isActive = true
            stack.frame = NSRect(x: 0, y: 0, width: 260, height: 28)
            alert.accessoryView = stack
        }
        alert.addButton(withTitle: "Cancel")
        let button = alert.addButton(withTitle: start ? "Start API" : "Stop API")
        button.hasDestructiveAction = !start
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertSecondButtonReturn else { return }
            if !start { self.localAPI.stop(); return }
            do {
                guard let port = Int(field.stringValue), (1024...65535).contains(port) else {
                    throw RuntimeError("Choose a port between 1024 and 65535.")
                }
                let selection = try ServingSelection(workload: "general", options: ["--prefer": self.variantPreference])
                try self.requestLocalAPI(selection: selection, warm: false, port: port)
            } catch {
                self.model.operationError = error.localizedDescription
                self.pushUpdate()
            }
        }
    }

    var variantPreference: String {
        (UserDefaults.standard.object(forKey: "preferUncensored") as? Bool ?? true) ? "uncensored" : "neutral"
    }

    func changeProfileModel(_ profile: RuntimeProfile, model: String) throws {
        guard let status = runtimeHub.observations[profile.id] else { throw RuntimeError("Refresh this server first.") }
        if profile.engine == .basalt && !status.loaded.isEmpty && !status.loaded.contains(model) {
            let alert = NSAlert()
            alert.messageText = "Switch the model on \(profile.id)?"
            alert.informativeText = "Loading \(model) replaces \(status.loaded.joined(separator: ", "))."
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Switch Model")
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        }
        guard runtimeHub.observations[profile.id]?.loaded == status.loaded else {
            throw RuntimeError("The loaded model changed. Review the server again.")
        }
        try runtimeHub.perform(.load, model: model, on: profile)
    }
}

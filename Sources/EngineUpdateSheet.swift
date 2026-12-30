import AppKit

@MainActor extension AppDelegate {
    func showEngineUpdates(in window: NSWindow) {
        guard window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Automatic Engine Updates"
        let installations = EngineKind.allCases.compactMap { model.engines[$0] }.filter { $0.updateLocation != nil }
        guard !installations.isEmpty else {
            alert.informativeText = model.engines.isEmpty ? "Still checking installed engines. Try again in a moment."
                : "No supported installations found. Pinned llama.cpp builds and external servers stay on their current versions."
            alert.beginSheetModal(for: window)
            return
        }
        alert.informativeText = "Check twice a day while Local AI Manager is open. Selected engines update one at a time when idle. A new version may need new benchmarks."
        let height: CGFloat = 54
        let form = NSView(frame: NSRect(x: 0, y: 0, width: 444, height: height * CGFloat(installations.count)))
        let choices = installations.enumerated().map { index, state in
            let name = state.kind.rawValue + (state.method == .homebrew ? " (Homebrew)" : "")
            let checkbox = NSButton(checkboxWithTitle: name, target: nil, action: nil)
            checkbox.state = automaticUpdates.isEnabled(state) ? .on : .off
            checkbox.isEnabled = automaticUpdates.active?.kind != state.kind
            let hint: String
            switch state.kind {
            case .ollama: hint = "Waits for you to quit Ollama. Doesn’t reopen it."
            case .splash: hint = state.method == .homebrew ? "Upgrades the Homebrew formula." : "Verifies the release, then moves the old version to the Trash."
            case .splish: hint = "On hiatus. Builds upstream commits in a clean checkout."
            case .mlx: hint = "Upgrades installed packages in \(EngineScanner.tilde(state.root ?? ""))."
            }
            let note = NSTextField(labelWithString: checkbox.isEnabled ? hint : "Update in progress. Wait for it to finish before changing this setting.")
            note.font = .systemFont(ofSize: 12)
            note.textColor = .secondaryLabelColor
            note.lineBreakMode = .byTruncatingMiddle
            note.toolTip = state.root
            checkbox.toolTip = state.root
            checkbox.setAccessibilityHelp(note.stringValue)
            for control in [checkbox, note] as [NSControl] {
                control.translatesAutoresizingMaskIntoConstraints = false
                form.addSubview(control)
            }
            NSLayoutConstraint.activate([
                checkbox.leadingAnchor.constraint(equalTo: form.leadingAnchor, constant: 6),
                checkbox.topAnchor.constraint(equalTo: form.topAnchor, constant: 4 + CGFloat(index) * height),
                note.leadingAnchor.constraint(equalTo: checkbox.leadingAnchor, constant: 21),
                note.topAnchor.constraint(equalTo: checkbox.bottomAnchor, constant: 3),
                note.trailingAnchor.constraint(equalTo: form.trailingAnchor, constant: -6)
            ])
            return checkbox
        }
        alert.accessoryView = form
        alert.addButton(withTitle: "Save").isEnabled = !LibraryStore.readOnly
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] reply in
            guard let self, reply == .alertFirstButtonReturn, !LibraryStore.readOnly else { return }
            var checkNow = false
            for (state, checkbox) in zip(installations, choices) where checkbox.isEnabled {
                guard let current = self.model.engines[state.kind], current.updateLocation == state.updateLocation else { continue }
                let enabled = checkbox.state == .on
                if enabled && !self.automaticUpdates.isEnabled(current) { checkNow = true }
                self.automaticUpdates.setEnabled(enabled, for: current)
            }
            self.pushUpdate()
            if checkNow { self.checkEngineUpdates() }
        }
    }
}

import AppKit

/// Direct choices carry an instance identity, never a row number or display label.
struct ModelLoadChoice {
    let key: String
    let name: String
    let engine: String
    let detail: String
    let perform: @MainActor () throws -> Void
}

@MainActor final class ModelLoadSheet: NSObject {
    private let mode = NSSegmentedControl(labels: ["Automatic", "Choose Model"], trackingMode: .selectOne, target: nil, action: nil)
    private let target = NSPopUpButton()
    private let engine = NSPopUpButton()
    private let preset = NSSegmentedControl(labels: ["Performance", "Memory Saver"], trackingMode: .selectOne, target: nil, action: nil)
    private let note = NSTextField(wrappingLabelWithString: "")
    private let targetLabel = NSTextField(labelWithString: "Workload")
    private let presetLabel = NSTextField(labelWithString: "Optimize for")
    private let prompt = NSAlert()
    private let options: () -> [ModelLoadChoice]
    private var choices: [ModelLoadChoice] = []
    private var manual: Bool { mode.selectedSegment == 1 }
    private static let engines: [RuntimeID] = [.splash, .llamaCPP, .ollama, .mlx, .rapidMLX]
    private static let workloads: [(String, String)] = [
        ("Everyday Use", "general"), ("Conversation", "chat"), ("Coding", "coding"), ("Swift", "swift"), ("Python", "python"),
        ("Intelligence", "intelligence"), ("Reasoning", "reasoning"), ("Multilingual", "multilingual"),
        ("Tool Use", "tools"), ("Agent Workflows", "agent"), ("Structured JSON", "json"), ("Invoices", "invoices"),
        ("Documents", "documents"), ("Business Tasks", "business"), ("Retrieval · 32K", "retrieval"), ("Quick Tasks", "quick"), ("Routing", "routing")
    ]

    init(options: @escaping () -> [ModelLoadChoice]) {
        self.options = options
        super.init()
        mode.selectedSegment = 0
        preset.selectedSegment = 0
        mode.target = self; mode.action = #selector(changeMode)
        engine.target = self; engine.action = #selector(changeEngine)
        target.target = self; target.action = #selector(updateNote)
        mode.setAccessibilityLabel("Selection method")
        engine.setAccessibilityLabel("Engine")
        target.cell?.lineBreakMode = .byTruncatingMiddle
        preset.setAccessibilityLabel("Optimize for")
        // NSAlert sizes its accessory by frame. Keep the fields independent of
        // their selected titles, including very long model names and paths.
        let form = NSView(frame: NSRect(x: 0, y: 0, width: 432, height: 198))
        func row(_ label: NSTextField, _ control: NSControl, at offset: CGFloat) {
            for view in [label, control] {
                view.translatesAutoresizingMaskIntoConstraints = false
                form.addSubview(view)
            }
            control.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            NSLayoutConstraint.activate([
                label.trailingAnchor.constraint(equalTo: control.leadingAnchor, constant: -12),
                label.centerYAnchor.constraint(equalTo: control.centerYAnchor),
                control.leadingAnchor.constraint(equalTo: form.leadingAnchor, constant: 96),
                control.trailingAnchor.constraint(equalTo: form.trailingAnchor),
                control.centerYAnchor.constraint(equalTo: form.topAnchor, constant: offset)
            ])
        }
        row(NSTextField(labelWithString: "Selection"), mode, at: 14)
        row(NSTextField(labelWithString: "Engine"), engine, at: 48)
        row(targetLabel, target, at: 82)
        row(presetLabel, preset, at: 116)
        form.addSubview(note)
        note.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            note.leadingAnchor.constraint(equalTo: form.leadingAnchor),
            note.trailingAnchor.constraint(equalTo: form.trailingAnchor),
            note.bottomAnchor.constraint(equalTo: form.bottomAnchor),
            note.topAnchor.constraint(equalTo: form.topAnchor, constant: 140)
        ])
        note.font = .systemFont(ofSize: 12)
        note.textColor = .secondaryLabelColor
        note.preferredMaxLayoutWidth = form.bounds.width
        note.lineBreakMode = .byWordWrapping
        prompt.messageText = "Load Model"
        prompt.accessoryView = form
        prompt.addButton(withTitle: "Load")
        prompt.addButton(withTitle: "Cancel")
        changeMode()
    }

    @objc private func changeMode() {
        preset.isHidden = manual
        presetLabel.isHidden = manual
        targetLabel.stringValue = manual ? "Model" : "Workload"
        target.setAccessibilityLabel(targetLabel.stringValue)
        engine.removeAllItems()
        if manual {
            choices = options()
            engine.addItems(withTitles: Set(choices.map(\.engine)).sorted())
        } else {
            engine.addItems(withTitles: ["Automatic Engine"] + Self.engines.map { RuntimeCatalog.descriptor($0).name })
        }
        changeEngine()
    }

    @objc private func changeEngine() {
        target.removeAllItems()
        if manual {
            for choice in choices where choice.engine == engine.titleOfSelectedItem {
                let item = NSMenuItem(title: choice.name, action: nil, keyEquivalent: "")
                item.representedObject = choice.key
                item.toolTip = choice.detail
                target.menu?.addItem(item)
            }
        } else { target.addItems(withTitles: Self.workloads.map { $0.0 }) }
        if target.numberOfItems > 0 { target.selectItem(at: 0) }
        updateNote()
    }

    @objc private func updateNote() {
        let selected = choices.first { $0.key == target.selectedItem?.representedObject as? String }
        note.stringValue = manual ? selected?.detail ?? "No direct choices. Download a model in Model Library or add a profile in Engines."
            : "Loads a benchmarked model and starts the local API if needed. This can replace the API’s current model. Any app on this Mac can use it without a password. Idle models unload after five minutes."
        target.toolTip = target.titleOfSelectedItem
        note.toolTip = note.stringValue
        prompt.buttons[0].isEnabled = !manual || selected != nil
    }

    func present(app: AppDelegate, in window: NSWindow) {
        prompt.beginSheetModal(for: window) { [self, weak app] reply in
            guard let app, reply == .alertFirstButtonReturn else { return }
            do {
                if manual {
                    guard let key = target.selectedItem?.representedObject as? String,
                          let choice = options().first(where: { $0.key == key && $0.engine == engine.titleOfSelectedItem }) else {
                        throw RuntimeError("This choice changed. Open Load Model again.")
                    }
                    try choice.perform()
                } else {
                    let index = engine.indexOfSelectedItem
                    guard (0...Self.engines.count).contains(index), Self.workloads.indices.contains(target.indexOfSelectedItem) else {
                        throw RuntimeError("Select a workload and engine first.")
                    }
                    let override = index > 0 ? Self.engines[index - 1].rawValue : "auto"
                    let selector = try ServingSelection(workload: Self.workloads[target.indexOfSelectedItem].1, options: [
                        "--engine": override, "--preset": preset.selectedSegment == 0 ? "performance" : "memory-saver",
                        "--prefer": app.variantPreference
                    ])
                    try app.requestLocalAPI(selection: selector, warm: true, port: app.localAPI.port)
                }
            } catch {
                app.model.operationError = error.localizedDescription
                app.pushUpdate()
            }
        }
    }
}

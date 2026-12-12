import AppKit
import Foundation

@main
struct Regression {
    @MainActor static func main() throws {
        let home = AppPaths.home
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let scratch = URL(fileURLWithPath: home).resolvingSymlinksInPath()
        precondition(scratch.path == executable.deletingLastPathComponent().path && scratch.lastPathComponent.hasPrefix("local-ai-check."))
        let fm = FileManager.default
        let file = ServerFile(url: URL(fileURLWithPath: home + "/servers.json"))
        let malformed = Data("[{".utf8)
        try malformed.write(to: file.url)
        do {
            try file.update { $0 = []; return true }
            preconditionFailure("Replaced an invalid configuration")
        } catch is ModelOperationError {}
        let original = try Data(contentsOf: file.url)
        precondition(original == malformed)
        try Data(#"[{"name":"My server","custom":42}]"#.utf8).write(to: file.url)
        try file.update { $0.append(["panel": true]); return true }
        let preserved = try file.entries()
        precondition(preserved.first?["custom"] as? Int == 42 && preserved.last?["panel"] as? Bool == true)

        let dir = LibraryScanner.repoDir("Studio/Small")
        let snap = dir + "/snapshots/s1"
        try fm.createDirectory(atPath: dir + "/blobs", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: snap, withIntermediateDirectories: true)
        let blob = dir + "/blobs/selected"
        let other = dir + "/blobs/other"
        let untouched = Data("unrelated checkpoint".utf8)
        try Data([0, 1, 2]).write(to: URL(fileURLWithPath: blob))
        try untouched.write(to: URL(fileURLWithPath: other))
        try fm.createSymbolicLink(atPath: snap + "/model-Q4.gguf", withDestinationPath: blob)
        try fm.createSymbolicLink(atPath: snap + "/checkpoint.bin", withDestinationPath: other)
        try fm.createSymbolicLink(atPath: home + "/model", withDestinationPath: snap)
        let location = ModelLocation(repo: "Studio/Small", directory: dir)
        precondition(location.matches("studio/small") && location.matches("~/model") && !location.matches(dir + "2"))
        let canonical = (blob as NSString).resolvingSymlinksInPath
        let root = AppDelegate.splashModelsDir
        let assembly = root + "/.resolved/a"
        try fm.createDirectory(atPath: assembly, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: root + "/Studio", withIntermediateDirectories: true)
        let pin = root + "/Studio/Small:Q4"
        try fm.createSymbolicLink(atPath: pin, withDestinationPath: assembly)
        let manifest: [String: Any] = ["model": "Studio/Small:Q4", "files": ["target/a": ["path": blob]]]
        try JSONSerialization.data(withJSONObject: manifest).write(to: URL(fileURLWithPath: assembly + "/model.json"))
        do {
            try LibraryScanner.removeHubBlobs([canonical])
            preconditionFailure("Removed a newly shared blob")
        } catch is LibraryScanner.DeleteError {}
        precondition(fm.fileExists(atPath: blob))
        try fm.removeItem(atPath: pin)
        try LibraryScanner.withStoreLocks([root]) { try LibraryScanner.removeHubBlobs([canonical]) }
        let remaining = try Data(contentsOf: URL(fileURLWithPath: snap + "/checkpoint.bin"))
        precondition(!fm.fileExists(atPath: blob) && remaining == untouched)
        print("PASS: invalid configuration, custom fields, symlink/repo matching, shared weights, selective deletion")

        let parsed = MlxProcess(line: "  2345  12345 /env/bin/python3 -m mlx_lm.server --model=Studio/Small --port=8111")
        precondition(parsed?.path == "Studio/Small" && parsed?.port == 8111)
        precondition(MlxProcess(line: "2346 12345 /bin/sh -c /env/bin/mlx_lm.server --port 8111") == nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let manager = AppDelegate()
        let model = manager.model
        let copy = LibraryInstance(backend: .mlx, ref: snap, repo: "Studio/Small", repoDir: dir, weightsBytes: 3, files: [:])
        model.mlxServers = [MlxServerState(name: "Manual", port: 8111, binary: "mlx_lm.server", args: ["--model=Studio/Small"])]
        precondition(manager.deleteBlocker(copy) != nil)
        model.mlxServers[0].running = true
        model.mlxServers[0].args = ["--model", "~/model"]
        model.mlxServers[0].panel = true
        precondition(manager.deleteBlocker(copy) != nil && manager.flushPlan().external.count == 1)
        model.mlxServers = []
        model.engineJobs[.mlx] = EngineJob(kind: .mlx, action: "Updating", usesHomebrew: false, step: "Installing")
        precondition(model.startBlocker(.mlx) != nil && model.startBlocker(.ollama) == nil)
        model.engineJobs = [:]
        model.hfJob = HFJob(target: .splash, model: "Studio/Small", status: "Starting")
        precondition(manager.engineBlocker(.splish, removing: true) != nil)
        manager.cancelHFJob()
        precondition(model.activeJob == nil && manager.engineBlocker(.splish, removing: true) == nil)
        print("PASS: process identity, saved and running models, external flush, maintenance exclusion, cancellation")

        // Real AppKit rows, actions and keyboard events with synthetic model metadata.
        let gib = 1_073_741_824.0
        let models = ["Orchard-27B-Instruct:Q8_0", "Orchard-27B-Instruct:Q4_K_M", "Meadow-8B:Q5_K_M"].enumerated().map { index, name in
            let instance = LibraryInstance(backend: .ollama, ref: name, repo: "Studio/Orchard", weightsBytes: [26.6, 15.3, 5.4][index] * gib, files: [:])
            return LibraryModel(key: name.lowercased(), name: name, repo: instance.repo, instances: [instance])
        }
        model.library = LibrarySnapshot(models: models, diskBytes: 47.3 * gib, duplicates: [], freeBytes: 128 * gib, scannedAt: Date())
        model.ollamaUp = true
        model.installed = models.map(\.name)
        model.loaded = [OllamaLoaded(name: models[2].name, sizeGB: 6.5, contextLength: 8192, expiresAt: nil)]
        model.appGB = model.totalGB * 0.45
        model.wiredGB = 4
        model.compressedGB = 1.5
        model.freeGB = model.totalGB - model.appGB - 5.5
        for i in 0..<150 {
            model.history.append(RamSample(t: Date().addingTimeInterval(Double(i - 149) * 2), usedFrac: model.usedFrac + sin(Double(i) / 7) / 80, llmFrac: 6.5 / model.totalGB))
        }
        manager.toggleFavorite(key: models[0].key, name: models[0].name)
        for kind in EngineKind.allCases { model.engines[kind] = EngineState(kind: kind) }
        model.engines[.ollama] = EngineState(kind: .ollama, installed: true, method: .app, version: "1.0", root: "/Applications/Ollama.app", latest: "1.1")
        model.enginesScannedAt = Date()
        UserDefaults.standard.set(Date(), forKey: "enginesCheckedAt")
        let panel = PanelContentView(model: model, appDelegate: manager)
        let window = NSWindow(contentRect: panel.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Local AI Manager"
        window.contentView = panel
        window.makeKeyAndOrderFront(nil)
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func key(_ key: String) {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                        windowNumber: window.windowNumber, context: nil, characters: key,
                                        charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0)!
            precondition(panel.performKeyEquivalent(with: event))
            window.setContentSize(NSSize(width: PanelContentView.preferredWidth, height: panel.fittedHeight))
            panel.layoutSubtreeIfNeeded()
        }
        let output = CommandLine.arguments.last!
        for (name, mode) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: mode)
            for (index, page) in ["running", "library", "engines"].enumerated() {
                key(String(index + 1))
                RunLoop.current.run(until: Date().addingTimeInterval(0.23))
                let path = output + "/\(page)-\(name).png"
                manager.snapshotDebugWindow(to: path)
                precondition(NSImage(contentsOfFile: path) != nil)
            }
        }
        key("f")
        let labels = descendants(panel).compactMap { ($0 as? NSTextField)?.stringValue }
        precondition(labels.contains { $0.contains("Q8_0") } && labels.contains { $0.contains("Q4_K_M") })
        let menus = descendants(panel).compactMap { ($0 as? NSPopUpButton)?.menu }
        let menu = menus.first { $0.items.contains { $0.title.hasPrefix("Delete from") } }!
        menu.performActionForItem(at: menu.items.firstIndex { $0.title.hasPrefix("Delete from") }!)
        precondition(descendants(panel).contains { ($0 as? NSButton)?.title == "Delete" })
        manager.snapshotDebugWindow(to: output + "/confirm-dark.png")
        precondition(panel.cancelCurrentAction())
        precondition(!descendants(panel).contains { ($0 as? NSButton)?.title == "Delete" })
        let controls = descendants(panel)
        let online = controls.compactMap { $0 as? NSButton }.first { $0.title == "Hugging Face" }!
        if online.state == .on { online.performClick(nil) }
        let search = controls.compactMap { $0 as? NSSearchField }.first!
        search.stringValue = "Orchard"
        panel.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
        RunLoop.current.run(until: Date().addingTimeInterval(0.9))
        let visible = descendants(panel).compactMap { ($0 as? NSTextField)?.stringValue }
        precondition(visible.contains("Orchard-27B-Instruct") && !visible.contains("Meadow-8B"))
        precondition(!model.hfSearching && model.hfQuery.isEmpty && model.hfError == nil)
        manager.snapshotDebugWindow(to: output + "/local-search-dark.png")
        precondition(panel.cancelCurrentAction() && search.stringValue.isEmpty)
        model.loaded = (1...30).map { OllamaLoaded(name: "Server-\($0)", sizeGB: 0.5, contextLength: nil, expiresAt: nil) }
        key("1")
        let scrolls = descendants(panel).compactMap { $0 as? NSScrollView }.filter { !$0.isHiddenOrHasHiddenAncestor }
        precondition(scrolls.contains { ($0.documentView?.bounds.height ?? 0) > $0.contentView.bounds.height })
        print("PASS: light/dark AppKit rendering, keyboard navigation, distinct variants, delete cancellation, scroll overflow")
    }
}

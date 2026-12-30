import AppKit
import Foundation

@main
struct Regression {
    @MainActor static func main() throws {
        let home = AppPaths.home
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        if executable.lastPathComponent == "llama-server" {
            try ForegroundFixture.respond()
            return
        }
        let scratch = URL(fileURLWithPath: home).resolvingSymlinksInPath()
        precondition(scratch.path == executable.deletingLastPathComponent().path && scratch.lastPathComponent.hasPrefix("local-ai-check."))
        // AppKit can stop Swift's async-main run loop before an awaited UI
        // interaction resumes. Keep its event pump alive until the checks finish.
        Task { @MainActor in
            do {
                try await checks(home: home)
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("Regression failed: \(error)\n".utf8))
                exit(1)
            }
        }
        if CommandLine.arguments.contains("--benchmark-only") { dispatchMain() }
        let app = NSApplication.shared
        app.setActivationPolicy(CommandLine.arguments.contains("--ui-only") ? .regular : .accessory)
        app.run()
    }

    @MainActor private static func checks(home: String) async throws {
        let fm = FileManager.default
        if !CommandLine.arguments.contains("--ui-only") {
            try await LoopAdapterChecks.run(home: home)
            try await RapidTuningChecks.run(home: home)
            try await EnhancementChecks.run(home: home)
            try await IntelligenceChecks.run(home: home)
        }
        if CommandLine.arguments.contains("--enhancements-only") {
            try BenchmarkInspectorChecks.run(home: home)
            try BenchmarkMemoryChecks.run()
            try await BenchmarkStreamChecks.run()
            try await BenchmarkChecks.run(home: home)
            try await RecommendationChecks.run(home: home)
            try await QualityChecks.run()
            try QualityBusinessChecks.run()
            try await QualityCodeChecks.run()
            try await ServingChatChecks.run()
            try await ServingSessionChecks.run(home: home)
            try await LocalAPIChecks.run(home: home)
            try await runWindowChecks(manager: AppDelegate())
            return
        }
        if !CommandLine.arguments.contains("--benchmark-only") { try EngineUpdateChecks.run(home: home) }
        if !CommandLine.arguments.contains("--ui-only") {
            try ProfileEditChecks.run(home: home)
            try await RuntimeActivityChecks.sharedModels()
            try await RuntimeActivityChecks.run(home: home)
            try await LocalAPIChecks.run(home: home)
        }
        if CommandLine.arguments.contains("--runtime-only") {
            try CatalogChecks.run(home: home)
            try OwnedServerChecks.run(home: home)
            try await BackendChecks.checkPolling(home: home)
            try await RuntimeClientChecks.run()
            try await ForegroundFixture.run(home: home)
            try await ServingSessionChecks.run(home: home)
            try await ServingHTTPChecks.run()
            try await runWindowChecks(manager: AppDelegate())
            return
        }
        if CommandLine.arguments.contains("--ui-only") {
            try await runWindowChecks(manager: AppDelegate())
            return
        }
        try BenchmarkInspectorChecks.run(home: home)
        try BenchmarkMemoryChecks.run()
        try await BenchmarkStreamChecks.run()
        try await BenchmarkChecks.run(home: home)
        try await RecommendationChecks.run(home: home)
        try await LlamaBuildChecks.run(home: home)
        try await ServingHTTPChecks.run()
        try await ServingChatChecks.run()
        try await ServingSessionChecks.run(home: home)
        try await ExternalBenchmarkChecks.run(home: home)
        try await QualityChecks.run()
        try QualityBusinessChecks.run()
        try await QualityCodeChecks.run()
        print("PASS: benchmark metadata, memory, stream timing, workload scoring, cancellation and history")
        if CommandLine.arguments.contains("--benchmark-only") {
            try CatalogChecks.run(home: home)
            try OwnedServerChecks.run(home: home)
            try await RuntimeClientChecks.run()
            try await BackendChecks.checkPolling(home: home)
            try await ForegroundFixture.run(home: home)
            print("PASS: benchmark server validation and runtime clients")
            return
        }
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
        let starting = HFJob(target: .splash, model: "Studio/Small", status: "Starting")
        model.jobs.begin(starting)
        precondition(manager.engineBlocker(.splish, removing: true) != nil)
        manager.cancelHFJob(starting.id)
        precondition(!model.jobs.busy && manager.engineBlocker(.splish, removing: true) == nil)
        try BackendChecks.run(home: home, app: manager)
        try CatalogChecks.run(home: home)
        try OwnedServerChecks.run(home: home)
        try await RuntimeClientChecks.run()
        try await BackendChecks.checkPolling(home: home)
        try await ForegroundFixture.run(home: home)
        print("PASS: process identity, saved and running models, external flush, maintenance exclusion, cancellation")
        try await runWindowChecks(manager: manager)
    }

    @MainActor static func runWindowChecks(manager: AppDelegate) async throws {
        let model = manager.model

        // Real AppKit rows, actions and keyboard events with synthetic model metadata.
        let gib = 1_073_741_824.0
        let models = ["Orchard-27B-Instruct:Q8_0", "Orchard-27B-Instruct:Q4_K_M", "Meadow-8B:Q5_K_M",
                      "Studio-Long-Context-Reasoning-Mixture-of-Experts-Instruct-2026-Preview-35B-A3B:Q4_K_M"].enumerated().map { index, name in
            let instance = LibraryInstance(backend: .ollama, ref: name, repo: "Studio/Orchard", weightsBytes: [26.6, 15.3, 5.4, 19.2][index] * gib, files: [:])
            return LibraryModel(key: name.lowercased(), name: name, repo: instance.repo, instances: [instance])
        }
        model.library = LibrarySnapshot(models: models, diskBytes: 66.5 * gib, duplicates: [], freeBytes: 128 * gib, scannedAt: Date())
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
        let dashboard = PanelContentView(model: model, appDelegate: manager)
        let pop = NSWindow(contentRect: dashboard.frame, styleMask: [.titled], backing: .buffered, defer: false)
        pop.title = "Local AI Manager"
        pop.contentView = dashboard
        pop.setContentSize(NSSize(width: PanelContentView.preferredWidth, height: dashboard.fittedHeight))
        let output = CommandLine.arguments.last!
        func settle(_ win: NSWindow) async throws {
            win.contentView?.layoutSubtreeIfNeeded()
            win.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(420))
        }
        pop.makeKeyAndOrderFront(nil)
        for (name, mode) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            pop.appearance = NSAppearance(named: mode)
            try await settle(pop)
            manager.snapshotDebugWindow(to: output + "/dashboard-\(name).png")
        }
        pop.orderOut(nil)
        let history = BenchmarkHistory(directory: URL(fileURLWithPath: AppPaths.home + "/preview-history"))
        let report = try WorkspaceEvidence.make(history: history)
        let workspace = ManagementWindow(app: manager, history: history)
        manager.management = workspace
        workspace.open(.library)
        let window = workspace.window!
        let panel = workspace.panel
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func key(_ key: String) {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                        windowNumber: window.windowNumber, context: nil, characters: key,
                                        charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0)!
            precondition(window.performKeyEquivalent(with: event))
            window.contentView?.layoutSubtreeIfNeeded()
        }
        for (name, mode) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: mode)
            for (shortcut, page) in [("1", "running"), ("2", "library"), ("3", "engines"), ("4", "recommendations"), ("5", "benchmarks"), (",", "settings")] {
                key(shortcut)
                if shortcut == "4" {
                    descendants(window.contentView!).compactMap { $0 as? RecommendationsPane }.first?.displayPreview(report)
                }
                try await settle(window)
                let path = output + "/\(page)-\(name).png"
                manager.snapshotDebugWindow(to: path, window: window)
                precondition(NSImage(contentsOfFile: path) != nil)
            }
        }
        key("3")
        let auto = descendants(panel).compactMap { $0 as? NSButton }.first { $0.title == "Automatic Updates…" }!
        auto.performClick(nil)
        try await settle(window)
        guard let updateSheet = window.attachedSheet else { preconditionFailure("Missing automatic update options") }
        let options = descendants(updateSheet.contentView!).compactMap { $0 as? NSButton }
        precondition(!options.contains { $0.title == "MLX" || $0.title == "Splish" }, "Uninstalled software was offered automatic maintenance")
        let optIn = options.first { $0.title == "Ollama" }!
        optIn.performClick(nil)
        precondition(optIn.state == .on)
        manager.snapshotDebugWindow(to: output + "/engine-updates-dark.png", window: window)
        window.endSheet(updateSheet, returnCode: .alertSecondButtonReturn)
        try await settle(window)
        precondition(!manager.automaticUpdates.isEnabled(model.engines[.ollama]!), "Cancel enabled unattended updates")
        let filter = descendants(panel).compactMap { $0 as? NSSegmentedControl }.first { $0.segmentCount == 3 && $0.label(forSegment: 0) == "Installed" }!
        for (segment, name) in [(1, "available"), (2, "connected")] {
            filter.selectedSegment = segment
            precondition(filter.sendAction(filter.action, to: filter.target))
            try await settle(window)
            let text = descendants(panel).compactMap { ($0 as? NSTextField)?.stringValue }
            if segment == 1 { precondition(text.contains("Strata") && text.contains("MLX-Serve") && text.contains("Basalt")) }
            if segment == 2 { precondition(text.contains("Live services")) }
            manager.snapshotDebugWindow(to: output + "/\(name)-dark.png", window: window)
        }
        key("l")
        try await settle(window)
        guard let sheet = window.attachedSheet else { preconditionFailure("Load Model did not present a sheet") }
        let fields = descendants(sheet.contentView!).compactMap { $0 as? NSTextField }
        let disclosure = fields.first { $0.stringValue.contains("without a password") }!
        precondition(disclosure.bounds.height >= 44 && disclosure.lineBreakMode == .byWordWrapping,
                     "Automatic loading clipped the local API access notice")
        manager.snapshotDebugWindow(to: output + "/load-dark.png", window: window)
        let mode = descendants(sheet.contentView!).compactMap { $0 as? NSSegmentedControl }.first { $0.label(forSegment: 0) == "Automatic" }!
        mode.selectedSegment = 1
        precondition(mode.sendAction(mode.action, to: mode.target))
        try await settle(sheet)
        let choices = descendants(sheet.contentView!).compactMap { $0 as? NSPopUpButton }.flatMap(\.itemTitles)
        precondition(choices.contains("Ollama") && !choices.contains(models[2].name), "Manual load offered the already running copy")
        let picker = descendants(sheet.contentView!).compactMap { $0 as? NSPopUpButton }.first { $0.itemTitles.contains(models[0].name) }!
        precondition(picker.bounds.width >= 300 && picker.bounds.width < sheet.frame.width, "Model picker collapsed or overflowed")
        manager.snapshotDebugWindow(to: output + "/manual-dark.png", window: window)
        window.endSheet(sheet, returnCode: .alertSecondButtonReturn)
        try await settle(window)
        manager.toggleLocalAPI(in: window)
        try await settle(window)
        guard let start = window.attachedSheet else { preconditionFailure("Missing API port sheet") }
        let port = descendants(start.contentView!).compactMap { $0 as? NSTextField }.first { $0.isEditable }!
        precondition(port.stringValue == String(manager.localAPI.port) && port.bounds.width >= 90, "Port field clipped")
        manager.snapshotDebugWindow(to: output + "/api-start-dark.png", window: window)
        window.endSheet(start, returnCode: .alertFirstButtonReturn)
        try await settle(window)
        precondition(manager.localAPI.phase == .stopped, "Cancel started a listener")
        key("f")
        precondition(workspace.page == .library && window.firstResponder is NSTextView, "Find should focus library search")
        window.setContentSize(window.contentMinSize)
        try await settle(window)
        let compactSize = window.frame.size
        let labels = descendants(panel).compactMap { ($0 as? NSTextField)?.stringValue }
        precondition(labels.contains { $0.contains("Q8_0") } && labels.contains { $0.contains("Q4_K_M") })
        let menus = descendants(panel).compactMap { ($0 as? NSPopUpButton)?.menu }
        let menu = menus.first { $0.items.contains { $0.title.hasPrefix("Delete from") } }!
        menu.performActionForItem(at: menu.items.firstIndex { $0.title.hasPrefix("Delete from") }!)
        precondition(descendants(panel).contains { ($0 as? NSButton)?.title == "Delete" })
        try await settle(window)
        manager.snapshotDebugWindow(to: output + "/confirm-dark.png", window: window)
        precondition(panel.cancelCurrentAction())
        precondition(!descendants(panel).contains { ($0 as? NSButton)?.title == "Delete" })
        let controls = descendants(panel)
        let online = controls.compactMap { $0 as? NSButton }.first { $0.title == "Hugging Face" }!
        if online.state == .on {
            online.state = .off
            precondition(online.sendAction(online.action, to: online.target))
        }
        let search = controls.compactMap { $0 as? NSSearchField }.first!
        search.stringValue = "Orchard"
        panel.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
        try await Task.sleep(for: .milliseconds(900))
        let visible = descendants(panel).compactMap { ($0 as? NSTextField)?.stringValue }
        precondition(visible.contains("Orchard-27B-Instruct") && !visible.contains("Meadow-8B"))
        precondition(!model.hfSearching && model.hfQuery.isEmpty && model.hfError == nil)
        manager.snapshotDebugWindow(to: output + "/local-search-dark.png", window: window)
        search.stringValue = "does-not-exist"
        panel.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
        try await settle(window)
        manager.snapshotDebugWindow(to: output + "/empty-dark.png", window: window)
        precondition(panel.cancelCurrentAction() && search.stringValue.isEmpty)
        model.loaded = (1...30).map { OllamaLoaded(name: "Server-\($0)", sizeGB: 0.5, contextLength: nil, expiresAt: nil) }
        key("1")
        try await settle(window)
        precondition(window.frame.size == compactSize, "A model refresh resized the manager")
        let scrolls = descendants(panel).compactMap { $0 as? NSScrollView }.filter { !$0.isHiddenOrHasHiddenAncestor }
        guard let overflow = scrolls.first(where: { ($0.documentView?.bounds.height ?? 0) > $0.contentView.bounds.height }) else {
            preconditionFailure("Expected an overflowing model list")
        }
        precondition(!overflow.hasVerticalScroller)
        let initialY = overflow.contentView.bounds.minY
        let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -160, wheel2: 0, wheel3: 0)!
        overflow.scrollWheel(with: NSEvent(cgEvent: wheel)!)
        try await settle(window)
        precondition(overflow.contentView.bounds.minY > initialY, "Hiding the scroll indicator disabled scrolling")
        window.close()
        manager.showManager(.engines)
        precondition(manager.management?.window === window && window.isVisible && workspace.page == .engines)
        window.close()
        try Data().write(to: URL(fileURLWithPath: AppPaths.home + "/ui-complete"))
        print("PASS: light/dark AppKit rendering, keyboard navigation, distinct variants, delete cancellation, scroll overflow")
    }
}

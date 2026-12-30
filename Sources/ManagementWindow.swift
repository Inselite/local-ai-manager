import AppKit

/// The menu owns the application lifetime. Closing this window must not close a
/// server, cancel a download, or create a second set of backend refresh timers.
enum ManagementPage: String, CaseIterable {
    case running = "Running", library = "Model Library", engines = "Engines"
    case recommendations = "Recommendations", benchmarks = "Benchmarks", settings = "Settings"

    var symbol: String {
        switch self {
        case .running: return "waveform.path.ecg"
        case .library: return "square.stack.3d.up"
        case .engines: return "cpu"
        case .recommendations: return "wand.and.stars"
        case .benchmarks: return "chart.bar.xaxis"
        case .settings: return "gearshape"
        }
    }

    var tab: PanelContentView.Tab? {
        switch self {
        case .running: return .running
        case .library: return .library
        case .engines: return .engines
        default: return nil
        }
    }

    static func shortcut(_ key: String) -> ManagementPage? {
        switch key {
        case "1": return .running
        case "2", "f": return .library
        case "3": return .engines
        case "4": return .recommendations
        case "5": return .benchmarks
        case ",": return .settings
        default: return nil
        }
    }
}

@MainActor extension AppDelegate {
    func showManager(_ page: ManagementPage? = nil, search: Bool = false) {
        if popover?.isShown == true { popover.performClose(nil) }
        if management == nil { management = ManagementWindow(app: self) }
        management?.open(page, search: search)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showManager()
        return true
    }
}

private final class WorkspaceWindow: NSWindow {
    weak var manager: ManagementWindow?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
              let key = event.charactersIgnoringModifiers, let manager else {
            return super.performKeyEquivalent(with: event)
        }
        if key == "l" { manager.select(.running); manager.panel.showLoadSheet(); return true }
        if let page = ManagementPage.shortcut(key) {
            manager.select(page, search: key == "f")
            return true
        }
        switch key {
        case "r": manager.refresh(); return true
        case "w": performClose(nil); return true
        case "m": performMiniaturize(nil); return true
        default: break
        }
        // An LSUIElement has no Edit menu to forward field-editor shortcuts.
        if let editor = firstResponder as? NSTextView {
            switch key {
            case "a": editor.selectAll(nil)
            case "c": editor.copy(nil)
            case "x": editor.cut(nil)
            case "v": editor.paste(nil)
            case "z": editor.undoManager?.undo()
            default: return super.performKeyEquivalent(with: event)
            }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == 53, manager?.cancelAction() == true { return }
        super.sendEvent(event)
    }
}

@MainActor final class ManagementWindow: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSTableViewDelegate, NSTableViewDataSource {
    private weak var app: AppDelegate?
    private let split = NSSplitViewController()
    private let sidebar = NSTableView()
    private let detail = NSView()
    let panel: PanelContentView
    private let history: BenchmarkHistory
    private(set) var page: ManagementPage = .library
    private var activeView: NSView?
    private var badges: [ManagementPage: String] = [:]
    private var adviceView: RecommendationsPane?
    private var resultsView: BenchmarksPane?
    private let rows: [ManagementPage?] = [nil, .running, .library, .engines, nil, .recommendations, .benchmarks, nil, .settings]
    private let groups = [0: "On This Mac", 4: "Insights", 7: "Application"]
    private static let refreshID = NSToolbarItem.Identifier("manager.refresh")
    private static let findID = NSToolbarItem.Identifier("manager.find")
    private static let serversID = NSToolbarItem.Identifier("manager.servers")

    init(app: AppDelegate, history: BenchmarkHistory = BenchmarkHistory(directory: URL(fileURLWithPath: AppPaths.stateDir))) {
        self.app = app
        self.history = history
        panel = PanelContentView(model: app.model, appDelegate: app, workspace: true)
        let window = WorkspaceWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 660),
                                     styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                     backing: .buffered, defer: false)
        super.init(window: window)
        window.manager = self
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.toolbarStyle = .unified
        window.title = page.rawValue
        window.setAccessibilityLabel("Local AI Manager")
        configureSidebar()
        let content = NSViewController()
        content.view = detail
        let item = NSSplitViewItem(viewController: content)
        item.minimumThickness = 550
        split.addSplitViewItem(item)
        split.splitView.dividerStyle = .thin
        window.contentViewController = split
        window.contentMinSize = NSSize(width: 810, height: 510)
        let toolbar = NSToolbar(identifier: "LocalAIManager.Workspace")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.setContentSize(NSSize(width: 980, height: 660))
        window.center()
        if !LibraryStore.readOnly { window.setFrameAutosaveName("LocalAIManager.Workspace") }
        split.splitView.setPosition(212, ofDividerAt: 0)
        if !LibraryStore.readOnly, let saved = UserDefaults.standard.string(forKey: "managementPage"),
           let restored = ManagementPage(rawValue: saved) { page = restored }
    }

    required init?(coder: NSCoder) { fatalError("Programmatic window") }

    func open(_ destination: ManagementPage? = nil, search: Bool = false) {
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        select(destination ?? page, search: search)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) { suspendPage() }

    private func suspendPage() {
        switch page {
        case .recommendations: adviceView?.suspend()
        case .benchmarks: resultsView?.suspend()
        case .settings: break
        default: panel.suspendPage()
        }
    }

    func select(_ destination: ManagementPage, search: Bool = false) {
        guard let app, let window else { return }
        let changed = page != destination
        if changed {
            window.makeFirstResponder(nil)
            suspendPage()
            page = destination
            if !LibraryStore.readOnly { UserDefaults.standard.set(destination.rawValue, forKey: "managementPage") }
        }
        if let row = rows.firstIndex(of: destination), sidebar.selectedRow != row {
            sidebar.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            sidebar.scrollRowToVisible(row)
        }
        window.title = page.rawValue
        let pane: NSView
        switch page {
        case .running, .library, .engines: pane = panel
        case .recommendations:
            let advice = adviceView ?? RecommendationsPane(history: history) { [weak self] in self?.select(.benchmarks) }
            adviceView = advice
            pane = advice
        case .benchmarks:
            let results = resultsView ?? BenchmarksPane(history: history)
            resultsView = results
            pane = results
        case .settings: pane = ManagerSettings.makeView(app: app)
        }
        if activeView !== pane {
            activeView?.removeFromSuperview()
            pane.translatesAutoresizingMaskIntoConstraints = false
            detail.addSubview(pane)
            NSLayoutConstraint.activate([
                pane.topAnchor.constraint(equalTo: detail.safeAreaLayoutGuide.topAnchor),
                pane.leadingAnchor.constraint(equalTo: detail.leadingAnchor),
                pane.trailingAnchor.constraint(equalTo: detail.trailingAnchor),
                pane.bottomAnchor.constraint(equalTo: detail.bottomAnchor)
            ])
            activeView = pane
        }
        if let tab = page.tab { panel.show(tab, search: search) }
        if page == .recommendations { adviceView?.refresh() }
        if page == .benchmarks { resultsView?.refresh() }
        updateBadges()
        if changed && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.14
            detail.layer?.add(fade, forKey: "section")
        }
    }

    func cancelAction() -> Bool { page.tab != nil && panel.cancelCurrentAction() }

    @objc func refresh() {
        switch page {
        case .recommendations: adviceView?.refresh()
        case .benchmarks: resultsView?.refresh()
        case .settings: select(.settings)
        default: panel.refreshNow()
        }
    }

    var visible: Bool { window?.occlusionState.contains(.visible) == true && window?.isVisible == true }

    func update(tick: Bool) {
        guard visible else { return }
        updateBadges()
        guard page.tab != nil else { return }
        if tick { panel.refreshVisibleTab() } else { panel.rebuild() }
    }

    private func updateBadges() {
        guard let model = app?.model else { return }
        let count = model.activity.modelCount
        let updates = model.engines.values.filter(\.updateAvailable).count
        let jobs = model.jobs.running.count
        let values: [ManagementPage: String] = [
            .running: count > 0 ? String(count) : "",
            .library: jobs > 0 ? "↓ \(jobs)" : model.library.map { String($0.models.count) } ?? "",
            .engines: updates > 0 ? "↑ \(updates)" : ""
        ]
        guard badges != values else { return }
        badges = values
        for (index, page) in rows.enumerated() {
            guard let page, let cell = sidebar.view(atColumn: 0, row: index, makeIfNecessary: false) as? SidebarCell else { continue }
            cell.badge.stringValue = badges[page] ?? ""
        }
    }

    private func configureSidebar() {
        let controller = NSViewController()
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = false
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        let column = NSTableColumn(identifier: .init("sections"))
        column.resizingMask = .autoresizingMask
        sidebar.addTableColumn(column)
        sidebar.headerView = nil
        sidebar.style = .sourceList
        sidebar.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        sidebar.intercellSpacing = NSSize(width: 0, height: 2)
        sidebar.allowsEmptySelection = false
        sidebar.allowsMultipleSelection = false
        sidebar.floatsGroupRows = false
        sidebar.setAccessibilityLabel("Local AI Manager sections")
        sidebar.delegate = self
        sidebar.dataSource = self
        scroll.documentView = sidebar
        controller.view = scroll
        let item = NSSplitViewItem(sidebarWithViewController: controller)
        item.minimumThickness = 198
        item.maximumThickness = 260
        item.canCollapse = true
        split.addSplitViewItem(item)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool { rows[row] == nil }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { rows[row] != nil }
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { rows[row] == nil ? 30 : 32 }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if let destination = rows[row] { return SidebarCell(destination, badge: badges[destination] ?? "") }
        let label = NSTextField(labelWithString: groups[row] ?? "")
        label.font = .systemFont(ofSize: 11, weight: .semibold)
        label.textColor = .secondaryLabelColor
        let header = NSTableCellView()
        label.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(label)
        header.textField = label
        NSLayoutConstraint.activate([label.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 20),
                                     label.bottomAnchor.constraint(equalTo: header.bottomAnchor, constant: -4)])
        return header
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        let index = sidebar.selectedRow
        if rows.indices.contains(index), let destination = rows[index], destination != page { select(destination) }
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .sidebarTrackingSeparator, .flexibleSpace, Self.findID, Self.refreshID, Self.serversID]
    }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarAllowedItemIdentifiers(toolbar) }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.target = self
        let symbol: String
        switch identifier {
        case Self.findID:
            item.label = "Find Models"; item.toolTip = "Find models (⌘F)"; symbol = "magnifyingglass"; item.action = #selector(findModels)
        case Self.refreshID:
            item.label = "Refresh"; item.toolTip = "Refresh (⌘R)"; symbol = "arrow.clockwise"; item.action = #selector(refresh)
        case Self.serversID:
            item.label = "Servers"; item.toolTip = "Server profiles and downloads"; symbol = "server.rack"; item.action = #selector(servers(_:))
        default: return nil
        }
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: item.label)
        return item
    }
    @objc private func findModels() { select(.library, search: true) }
    @objc private func servers(_ sender: NSToolbarItem) {
        guard let app, let window else { return }
        let point = window.convertPoint(toScreen: NSPoint(x: window.contentLayoutRect.maxX - 160, y: window.contentLayoutRect.maxY))
        app.runtimeMenu().popUp(positioning: nil, at: point, in: nil)
    }
}

private final class SidebarCell: NSTableCellView {
    let badge = NSTextField(labelWithString: "")

    init(_ page: ManagementPage, badge value: String) {
        super.init(frame: .zero)
        let icon = NSImageView(image: NSImage(systemSymbolName: page.symbol, accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = .controlAccentColor
        icon.widthAnchor.constraint(equalToConstant: 20).isActive = true
        let title = NSTextField(labelWithString: page.rawValue)
        title.font = .systemFont(ofSize: 13)
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        badge.stringValue = value
        badge.textColor = .secondaryLabelColor
        badge.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        let stack = NSStackView(views: [icon, title, NSView(), badge])
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
                                     stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
                                     stack.centerYAnchor.constraint(equalTo: centerYAnchor)])
        imageView = icon
        textField = title
        setAccessibilityLabel(page.rawValue)
    }
    required init?(coder: NSCoder) { fatalError("Programmatic cell") }
}

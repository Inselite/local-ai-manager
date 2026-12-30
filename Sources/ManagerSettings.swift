import AppKit
import ServiceManagement
import SwiftUI

@MainActor extension AppDelegate {
    func changeLogin(_ enable: Bool, in window: NSWindow?) {
        guard !AppPaths.hasAppLoginAgent else { return }
        do {
            if enable {
                try SMAppService.mainApp.register()
                if SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn’t change Open at Login"
            alert.informativeText = error.localizedDescription
            if let window { alert.beginSheetModal(for: window) } else { alert.runModal() }
        }
    }
}

struct ManagerSettings: View {
    @AppStorage("localSearchOnly") private var localOnly = false
    @AppStorage("preferUncensored") private var preferUncensored = true
    @AppStorage("showQuickLoad") private var showQuickLoad = true
    @State private var login = SMAppService.mainApp.status
    private let hasAgent = AppPaths.hasAppLoginAgent
    let changeLogin: (Bool) -> Void
    let updatePanel: () -> Void
    let manageUpdates: () -> Void

    @MainActor static func makeView(app: AppDelegate) -> NSView {
        let settings = ManagerSettings(changeLogin: { [weak app] enabled in
            app?.changeLogin(enabled, in: app?.management?.window)
        }, updatePanel: { [weak app] in app?.contentView?.rebuild() }, manageUpdates: { [weak app] in
            guard let app, let window = app.management?.window else { return }
            app.showEngineUpdates(in: window)
        })
        let host = NSHostingView(rootView: settings)
        host.sizingOptions = []
        return host
    }

    var body: some View {
        Form {
            Section("General") {
                if hasAgent {
                    LabeledContent("Open at Login") { Text("Managed by the installer").foregroundStyle(.secondary) }
                } else {
                    Toggle("Open at Login", isOn: Binding(get: {
                        login == .enabled || login == .requiresApproval
                    }, set: { enabled in
                        changeLogin(enabled)
                        login = SMAppService.mainApp.status
                    }))
                }
                if hasAgent || login == .requiresApproval {
                    Button("Open Login Items in System Settings…") { SMAppService.openSystemSettingsLoginItems() }
                }
                Toggle("Show Quick Load", isOn: $showQuickLoad)
                    .onChange(of: showQuickLoad) { _, _ in updatePanel() }
            }
            Section {
                LabeledContent("Automatic Updates") {
                    Button("Choose Engines…", action: manageUpdates)
                }
            } header: { Text("Engines") } footer: {
                Text("Check twice a day. Only selected installations update automatically. Running servers are never stopped.")
            }
            Section {
                Toggle("Include Hugging Face in searches", isOn: Binding(get: { !localOnly }, set: { localOnly = !$0 }))
            } header: { Text("Model Library") } footer: {
                Text("When enabled, searches in All Models are also sent to Hugging Face. Favorites and Unused always stay on this Mac.")
            }
            Section {
                Toggle("Prefer uncensored variants", isOn: $preferUncensored)
            } header: { Text("Recommendations") } footer: {
                Text("Prefer labeled variants within 10% of the best eligible result. Labels don’t guarantee behavior. All required checks must still pass.")
            }
            Section("Keyboard Shortcuts") {
                LabeledContent("Find a model", value: "⌘F")
                LabeledContent("Running, Model Library, Engines", value: "⌘1 – ⌘3")
                LabeledContent("Recommendations, Benchmarks", value: "⌘4 – ⌘5")
                LabeledContent("Refresh", value: "⌘R")
            }
        }
        .formStyle(.grouped)
        .scrollIndicators(.never, axes: .vertical)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            login = SMAppService.mainApp.status
        }
    }
}

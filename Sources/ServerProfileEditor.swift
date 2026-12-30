import AppKit
import SwiftUI

@MainActor enum ServerProfileEditor {
    static func present(app: AppDelegate, window: NSWindow, engine: RuntimeID? = nil, editing: RuntimeProfile? = nil,
                        installation: RuntimeInstallation? = nil) {
        do {
            guard !LibraryStore.readOnly else { throw RuntimeError("Another Local AI Manager instance owns this library. Profile changes are unavailable here.") }
            let snapshot = try app.runtimeHub.file.snapshot()
            if let editing, !snapshot.profiles.contains(editing) {
                throw RuntimeError("This profile changed. Reload the server profiles and reopen the editor.")
            }
            let found = app.runtimeHub.installations
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 590, height: 600),
                                styleMask: [.titled, .closable], backing: .buffered, defer: false)
            panel.title = editing == nil ? "Add Server Profile" : "Edit Server Profile"
            panel.isReleasedWhenClosed = false
            let view = ProfileEditorView(app: app, snapshot: snapshot, installations: found,
                                         requestedEngine: engine, original: editing, installation: installation) { [weak panel, weak window] in
                guard let panel else { return }
                window?.endSheet(panel)
            }
            panel.contentView = NSHostingView(rootView: view)
            window.beginSheet(panel)
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn’t open server profiles"
            alert.informativeText = error.localizedDescription
            alert.beginSheetModal(for: window)
        }
    }

    static let launchEngines = Set(RuntimeCatalog.all.filter { $0.family == .managed && $0.actions.contains(.start) }.map(\.id))

    /// Parsing is shared with the scratch checks; execution is never part of editing.
    static func makeProfile(name: String, engine: RuntimeID, endpoint: String, model: String,
                            context: String, executable: String, managed: Bool) throws -> RuntimeProfile {
        func trimmed(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let address = URL(string: trimmed(endpoint)), address.scheme != nil, address.host != nil else {
            throw RuntimeError("Enter a complete HTTP or HTTPS server address.")
        }
        let tokens = trimmed(context)
        let count: Int?
        if tokens.isEmpty { count = nil }
        else {
            guard let value = Int(tokens), (1...Int(Int32.max)).contains(value) else {
                throw RuntimeError("Context must be a positive token count no greater than 2147483647.")
            }
            count = value
        }
        let path = trimmed(model)
        let command = trimmed(executable)
        if managed {
            guard launchEngines.contains(engine), !command.isEmpty else {
                throw RuntimeError("Select the installed vendor server executable for a supported local launcher.")
            }
        }
        let profile = RuntimeProfile(id: trimmed(name), engine: engine, endpoint: address,
                                     model: path.isEmpty ? nil : path, context: count,
                                     executable: managed ? command : nil)
        try RuntimeProfiles.validate([profile])
        return profile
    }

    /// Match RuntimeHub.reload's ownership gate before changing anything on disk.
    static func mutationBlocker(app: AppDelegate, original: RuntimeProfile?, replacement: RuntimeProfile?,
                                snapshot: RuntimeProfiles.Snapshot) -> String? {
        let hub = app.runtimeHub
        if let original, hub.pid(original.id) != nil || hub.isChanging(original.id) {
            return "Stop \(original.id) or wait for its operation to finish before changing or removing it."
        }
        var proposed = snapshot.profiles
        if let original, let index = proposed.firstIndex(of: original) {
            if let replacement { proposed[index] = replacement } else { proposed.remove(at: index) }
        } else if let replacement { proposed.append(replacement) }
        // The hub also retains direct GGUF sessions on reload. Check collisions
        // with those ephemeral IDs and ports before writing the persistent file.
        do { try RuntimeProfiles.validate(proposed + hub.profiles.filter { hub.temporary.contains($0.id) }) }
        catch { return error.localizedDescription }
        for profile in hub.profiles where !hub.temporary.contains(profile.id) && !proposed.contains(profile) {
            if hub.pid(profile.id) != nil || hub.isChanging(profile.id) {
                return "Stop \(profile.id) or wait for its operation to finish before reloading changed profiles."
            }
        }
        if let replacement, replacement.isLocal,
           let message = app.portBlocker(replacement.port, for: nil) { return message }
        for profile in [original, replacement].compactMap({ $0 }) where profile.isLocal {
            if let owner = hub.localOwner(port: profile.port) {
                return "Port \(profile.port) is owned by \(owner). Stop it before changing this profile."
            }
        }
        return nil
    }
}

@MainActor private struct ProfileEditorView: View {
    let app: AppDelegate
    let snapshot: RuntimeProfiles.Snapshot
    let installations: [RuntimeInstallation]
    let original: RuntimeProfile?
    let close: () -> Void
    let choices: [RuntimeDescriptor]
    @State private var engine: RuntimeID
    @State private var name: String
    @State private var endpoint: String
    @State private var model: String
    @State private var context: String
    @State private var executable: String
    @State private var managed: Bool
    @State private var error: String?
    @State private var confirmNetwork = false
    @State private var confirmRemoval = false
    @State private var saved = false

    init(app: AppDelegate, snapshot: RuntimeProfiles.Snapshot, installations: [RuntimeInstallation],
         requestedEngine: RuntimeID?, original: RuntimeProfile?, installation: RuntimeInstallation?, close: @escaping () -> Void) {
        self.app = app
        self.snapshot = snapshot
        self.installations = installations
        self.original = original
        self.close = close
        let installed = Set(installations.map(\.engine))
        let choices = RuntimeCatalog.all.filter { $0.family != .builtIn }.sorted {
            if installed.contains($0.id) != installed.contains($1.id) { return installed.contains($0.id) }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        self.choices = choices
        let preferred = original?.engine ?? requestedEngine ?? (installed.contains(.llamaCPP) ? .llamaCPP : choices.first(where: { installed.contains($0.id) })?.id) ?? .openAI
        let selected = choices.contains(where: { $0.id == preferred }) ? preferred : .openAI
        let command = Self.installedExecutable(selected, in: installation.map { [$0] } ?? installations) ?? ""
        _engine = State(initialValue: selected)
        let base = installation?.llamaBuild == .dory ? "llama.cpp for Dory2" : RuntimeCatalog.descriptor(selected).name
        _name = State(initialValue: original?.id ?? Self.availableName(base, in: snapshot.profiles))
        _endpoint = State(initialValue: original?.endpoint.absoluteString ?? Self.defaultEndpoint(selected, app: app, profiles: snapshot.profiles))
        _model = State(initialValue: original?.model ?? "")
        _context = State(initialValue: original?.context.map(String.init) ?? "")
        _executable = State(initialValue: original?.executable ?? command)
        _managed = State(initialValue: original?.isLaunchable ?? (ServerProfileEditor.launchEngines.contains(selected) && !command.isEmpty))
    }

    private var local: Bool {
        guard let address = URL(string: endpoint.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        return RuntimeProfile(id: "preview", engine: engine, endpoint: address).isLocal
    }
    private var canLaunch: Bool { local && ServerProfileEditor.launchEngines.contains(engine) }
    private var supportsContext: Bool {
        local && (managed ? [.llamaCPP, .ds4, .mlxServe, .genie].contains(engine) : [.lmStudio, .llmster].contains(engine))
    }
    private var blocker: String? {
        ServerProfileEditor.mutationBlocker(app: app, original: original, replacement: original, snapshot: snapshot)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(original == nil ? "Add Server Profile" : "Edit Server Profile")
                .font(.system(size: 13, weight: .semibold))
            Form {
                Section {
                    Picker("Engine", selection: $engine) {
                        ForEach(choices, id: \.id) { descriptor in
                            Text(descriptor.name + (installations.contains(where: { $0.engine == descriptor.id }) ? " · installed" : ""))
                                .tag(descriptor.id)
                        }
                    }
                    TextField("Name", text: $name)
                    TextField("Server address", text: $endpoint)
                        .help("Managed launchers bind only to http://127.0.0.1:PORT. Connections can use HTTP or HTTPS.")
                }
                Section {
                    Toggle("Manage a local foreground server", isOn: Binding(get: { managed && canLaunch }, set: { managed = $0 }))
                        .disabled(!canLaunch)
                    if managed && local {
                        HStack {
                            TextField("Executable", text: $executable)
                            Button("Choose…") { chooseExecutable() }
                        }
                        HStack {
                            TextField(engine == .omlx ? "Model root directory" : "Local model path", text: $model)
                            Button("Choose…") { chooseModel() }
                        }
                        Text(modelHint)
                            .foregroundStyle(.secondary)
                        Text("Saving never starts a process. Start and Stop apply only to foreground children launched by this app.")
                            .foregroundStyle(.secondary)
                    } else {
                        Text(local ? "Monitor an existing server. A connection does not grant ownership of its process." :
                             "Remote connection: read-only health and model inventory. No launch, load, unload or stop controls.")
                            .foregroundStyle(.secondary)
                    }
                    if supportsContext {
                        TextField("Context tokens (optional)", text: $context)
                    }
                }
                if !local {
                    Section {
                        Text("Saving explicitly enables periodic network requests to this address. Do not include credentials; this editor does not store API keys.")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollIndicators(.never, axes: .vertical)
            if let message = error ?? blocker {
                Text(message).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("Profile error: \(message)")
            }
            HStack {
                if original != nil {
                    Button("Remove…", role: .destructive) { confirmRemoval = true }
                        .disabled(saved)
                }
                Spacer()
                Button(saved ? "Close" : "Cancel", action: close).keyboardShortcut(.cancelAction)
                Button("Save") { prepareSave() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(saved)
            }
        }
        .font(.system(size: 12))
        .padding(20)
        .frame(minWidth: 550, maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: engine) { old, new in
            if name == RuntimeCatalog.descriptor(old).name {
                name = Self.availableName(RuntimeCatalog.descriptor(new).name, in: snapshot.profiles)
            }
            endpoint = Self.defaultEndpoint(new, app: app, profiles: snapshot.profiles.filter { $0.id != original?.id })
            executable = Self.installedExecutable(new, in: installations) ?? ""
            managed = ServerProfileEditor.launchEngines.contains(new) && !executable.isEmpty
            if !supportsContext { context = "" }
            error = nil
        }
        .alert("Enable network monitoring?", isPresented: $confirmNetwork) {
            Button("Save and Connect") { save() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The app will periodically contact \(endpoint). Remote connections are read-only. Only proceed if you trust this server and are authorized to connect.")
        }
        .alert("Remove this server profile?", isPresented: $confirmRemoval) {
            Button("Remove Profile", role: .destructive) { persist(nil) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Only the saved profile is removed. No model files, executable or external process will be changed.")
        }
    }

    private func candidate() throws -> RuntimeProfile {
        let profile = try ServerProfileEditor.makeProfile(name: name, engine: engine, endpoint: endpoint,
                                                          model: model, context: supportsContext ? context : "",
                                                          executable: executable, managed: managed && local)
        if profile.isLaunchable {
            _ = try OwnedServers.arguments(for: profile)
            _ = try OwnedServers.executable(for: profile)
        }
        return profile
    }

    private func prepareSave() {
        do {
            let profile = try candidate()
            if !profile.isLocal { confirmNetwork = true } else { persist(profile) }
        } catch { self.error = error.localizedDescription }
    }

    private func save() {
        do { persist(try candidate()) }
        catch { self.error = error.localizedDescription }
    }

    private func persist(_ profile: RuntimeProfile?) {
        do {
            guard !LibraryStore.readOnly else { throw RuntimeError("This instance is read-only. No changes were saved.") }
            if let message = ServerProfileEditor.mutationBlocker(app: app, original: original, replacement: profile, snapshot: snapshot) {
                throw RuntimeError(message)
            }
            try app.runtimeHub.file.save(profile, replacing: original, from: snapshot)
            saved = true
            app.reloadRuntimeProfiles()
            if let message = app.runtimeHub.configurationError {
                error = "The profile file was saved, but could not be reloaded: \(message) Close this editor and reload the profiles."
            } else { close() }
        } catch { self.error = error.localizedDescription }
    }

    private func chooseExecutable() {
        let panel = NSOpenPanel()
        panel.title = "Choose the installed vendor server executable"
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { executable = url.path }
    }

    private var modelHint: String {
        switch engine {
        case .rapidMLX: return "Choose a local MLX or safetensors model folder. Rapid-MLX can’t use GGUF files."
        case .mlxServe, .genie: return "Choose a supported local model folder or GGUF file. No repository IDs."
        case .llamaCPP, .ds4: return "Choose a local GGUF model file."
        default: return "Choose a local model directory."
        }
    }

    private func chooseModel() {
        let panel = NSOpenPanel()
        panel.title = [.mlxServe, .genie].contains(engine) ? "Choose a local model directory or GGUF file" : "Choose a local model"
        panel.canChooseDirectories = ![.llamaCPP, .ds4].contains(engine)
        panel.canChooseFiles = [.llamaCPP, .ds4, .mlxServe, .genie].contains(engine)
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { model = url.path }
    }

    private static func installedExecutable(_ engine: RuntimeID, in installations: [RuntimeInstallation]) -> String? {
        let expected: String
        switch engine {
        case .llamaCPP: expected = "llama-server"
        case .ds4: expected = "ds4-server"
        case .basalt: expected = "basalt"
        case .omlx: expected = "omlx"
        case .mlxServe: expected = "mlx-serve"
        case .rapidMLX, .genie: expected = engine.rawValue
        default: return nil
        }
        return installations.lazy.filter { $0.engine == engine }.compactMap(\.executable).first {
            $0.hasPrefix("/") && ($0 as NSString).lastPathComponent == expected && FileManager.default.isExecutableFile(atPath: $0)
        }
    }

    private static func availableName(_ base: String, in profiles: [RuntimeProfile]) -> String {
        let names = Set(profiles.map { $0.id.lowercased() })
        if !names.contains(base.lowercased()) { return base }
        var suffix = 2
        while names.contains("\(base) \(suffix)".lowercased()) { suffix += 1 }
        return "\(base) \(suffix)"
    }

    private static func defaultEndpoint(_ engine: RuntimeID, app: AppDelegate, profiles: [RuntimeProfile]) -> String {
        var port: Int
        switch engine {
        case .lmStudio, .llmster: port = 1234
        case .omlx, .genie, .rapidMLX: port = 8000
        case .mlxServe: port = 11234
        case .ds4: port = 8081
        case .basalt: port = 8082
        default: port = 8080
        }
        while port < 65535 && (profiles.contains { $0.isLocal && $0.port == port } || app.portBlocker(port, for: nil) != nil || app.localAPI.port == port) {
            port += 1
        }
        return "http://127.0.0.1:\(port)"
    }
}

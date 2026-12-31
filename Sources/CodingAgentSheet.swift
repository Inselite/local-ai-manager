import AppKit
import SwiftUI

@MainActor extension AppDelegate {
    func showCodingAgent(modelKey: String? = nil) {
        guard let window = management?.window, window.attachedSheet == nil else { return }
        let visible = window.screen?.visibleFrame.size ?? NSSize(width: 800, height: 800)
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0,
                                               width: min(560, max(300, visible.width - 60)),
                                               height: min(660, max(240, visible.height - 110))),
                            styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = "Coding Agent"
        panel.isReleasedWhenClosed = false
        let view = CodingAgentSheet(requested: modelKey) { [weak panel, weak window] in
            if let panel { window?.endSheet(panel) }
        }
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        panel.contentView = host
        window.beginSheet(panel)
    }
}

@MainActor private struct CodingAgentSheet: View {
    let requested: String?
    let close: () -> Void

    @State private var client: CodingClient
    @State private var executable: URL?
    @State private var project: String
    @State private var live = false
    @State private var preset = AgentPreset.performance
    @State private var tuning = AgentTuning(engine: .llamaCPP, context: 32768)
    @State private var saved = false
    @State private var configured: Bool
    @State private var enable = false
    @State private var models: [AgentModel] = []
    @State private var selectedID = ""
    @State private var selectionRestored = false
    @State private var loading = true
    @State private var revision = 0
    @State private var modelNotice: String?
    @State private var error: String?
    @State private var operation: Task<Void, Never>?

    private enum Preference {
        static let client = "codingAgent.client"
        static let model = "codingAgent.modelID"
        static let project = "codingAgent.project"
    }

    init(requested: String?, close: @escaping () -> Void) {
        self.requested = requested
        self.close = close
        let defaults = UserDefaults.standard
        let client = defaults.string(forKey: Preference.client).flatMap(CodingClient.init(rawValue:)) ?? .omp
        _client = State(initialValue: client)
        _executable = State(initialValue: client.executable)
        _project = State(initialValue: defaults.string(forKey: Preference.project) ?? "")
        _configured = State(initialValue: CodingAgentLauncher.configured)
    }

    private var model: AgentModel? { models.first { $0.key == selectedID } }
    private var choice: AgentChoice {
        if preset == .custom { return AgentChoice(preset: .custom, custom: tuning) }
        let original = try? model?.applying(AgentChoice(preset: preset)).tuning.thinking
        return AgentChoice(preset: preset, thinking: original == tuning.thinking ? nil : tuning.thinking)
    }

    private func select(_ preset: AgentPreset) {
        guard let model else { return }
        do {
            if preset != .custom { tuning = try model.applying(AgentChoice(preset: preset)).tuning }
            self.preset = preset
            error = nil
            saved = false
        } catch { self.error = error.localizedDescription }
    }

    private func resetSelection() {
        if let model {
            preset = model.choice.preset
            tuning = model.tuning
        }
        error = nil
        saved = false
    }
    private var busy: Bool { operation != nil }
    private var projectPath: String { AppPaths.expand(project) }
    private var absoluteProject: Bool { projectPath.hasPrefix("/") }
    private var ready: Bool {
        !LibraryStore.readOnly && !loading && !busy && executable != nil && model != nil &&
        absoluteProject && (configured || enable)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Coding Agent").font(.headline)
                Spacer()
                Picker("Section", selection: $live) {
                    Text("Launch").tag(false)
                    Text("Live Inference").tag(true)
                }.pickerStyle(.segmented).labelsHidden().fixedSize().disabled(busy)
            }.padding(.horizontal, 20).padding(.top, 18).padding(.bottom, 12)

            if live {
                if configured { AgentInference() }
                else {
                    ContentUnavailableView("Service not enabled", systemImage: "cpu",
                        description: Text("Enable local-ai on the Launch tab to inspect OMP and Pi sessions."))
                }
            } else { launchForm }

            Divider().padding(.top, 10)
            HStack(spacing: 10) {
                Button(live ? "Done" : "Cancel", action: close).keyboardShortcut(.cancelAction).disabled(busy)
                if busy {
                    ProgressView().controlSize(.small)
                    Text("Updating…").font(.callout).foregroundStyle(.secondary)
                } else if saved && !live {
                    Text("Preset saved").foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if !live {
                    Button("Save Preset") { submit(launch: false) }
                        .disabled(busy || loading || model == nil || !configured || LibraryStore.readOnly)
                        .help("Update this model in OMP and Pi without opening Terminal")
                    Button("Open in Terminal") { submit(launch: true) }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                        .disabled(!ready)
                }
            }.padding(.horizontal, 20).padding(.vertical, 14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: revision) { await discover() }
        .onChange(of: client) { _, value in executable = value.executable; error = nil }
        .onChange(of: selectedID) { _, _ in resetSelection() }
        .onChange(of: tuning) { _, _ in saved = false; error = nil }
        .onChange(of: project) { _, _ in error = nil }
        .onChange(of: enable) { _, _ in error = nil }
        .onDisappear { operation?.cancel() }
    }

    private var launchForm: some View {
            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        clientSection
                        modelSection
                        projectSection
                        serviceSection
                        if LibraryStore.readOnly {
                            Label("This instance is read-only. Opening agents and saving preferences are disabled.", systemImage: "lock")
                                .foregroundStyle(.secondary)
                        }
                        if let error {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Image(systemName: "exclamationmark.triangle").accessibilityHidden(true)
                                Text(error).textSelection(.enabled)
                            }.foregroundStyle(.red)
                        }
                        Color.clear.frame(height: 1).id("status")
                    }
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 20).padding(.vertical, 4)
                }
                .onChange(of: error) { _, value in
                    if value != nil { reader.scrollTo("status", anchor: .bottom) }
                }
            }
    }

    private var clientSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("Coding app").fontWeight(.medium)
                Spacer()
                Picker("Coding app", selection: $client) {
                    ForEach(CodingClient.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden().pickerStyle(.segmented).frame(width: 156)
            }
            if let executable {
                Label("\(client.rawValue) CLI available", systemImage: "checkmark.circle")
                    .foregroundStyle(.secondary)
                    .help(executable.path)
            } else {
                Label("\(client.rawValue) CLI not found", systemImage: "exclamationmark.circle")
                    .foregroundStyle(.orange)
                Text("Install the \(client.rawValue) command-line app, then refresh. Terminal is opened only when its CLI is available.")
                    .foregroundStyle(.secondary)
            }
        }.disabled(busy)
    }

    private var modelSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text("Local model").fontWeight(.medium)
                    Spacer()
                    Button("Refresh", systemImage: "arrow.clockwise") { revision += 1 }
                        .buttonStyle(.borderless).disabled(loading || busy)
                        .help("Recheck compatible local models and command-line apps")
                }
                if loading {
                    ProgressView("Finding compatible local models…").controlSize(.small)
                } else if models.isEmpty {
                    Label("No compatible local models", systemImage: "cpu")
                    Text("Install a local text model and a supported runtime in Library, then refresh. No model is downloaded or loaded here.")
                        .foregroundStyle(.secondary)
                } else {
                    Picker("Model", selection: Binding(get: { selectedID }, set: {
                        selectedID = $0
                        modelNotice = nil
                    })) {
                        Text("Choose a local model…").tag("")
                        ForEach(models, id: \.key) { item in
                            Text(item.label).tag(item.key)
                        }
                    }.labelsHidden().frame(maxWidth: .infinity, alignment: .leading)
                    if let model {
                        Picker("Preset", selection: Binding(get: { preset }, set: select)) {
                            ForEach(AgentPreset.allCases, id: \.self) { item in
                                Text(item.title).tag(item)
                            }
                        }.help(AgentRanking.explanation(preset: preset))
                        if preset == .custom {
                            AgentTuningControls(model: model, settings: $tuning)
                        } else {
                            Text("\(engineName(tuning.engine.rawValue)) · \(tuning.context.formatted()) token context")
                                .fontWeight(.medium).help(model.label)
                            Text(tuning.summary).foregroundStyle(.secondary)
                        }
                        if model.reasoning {
                            Picker("Reasoning", selection: $tuning.thinking) {
                                if !model.requiresThinking { Text("Off").tag(BenchmarkSuite.Thinking.off) }
                                Text("Low").tag(BenchmarkSuite.Thinking.low)
                                Text("High").tag(BenchmarkSuite.Thinking.high)
                                Text("Extra High").tag(BenchmarkSuite.Thinking.xhigh)
                            }.pickerStyle(.segmented)
                        }
                        if let preview = try? model.applying(choice) {
                            Text(preview.evidence(thinking: tuning.thinking)).foregroundStyle(.secondary)
                        }
                    }
                }
                if let modelNotice {
                    Text(modelNotice).foregroundStyle(.orange)
                }
                Text("Opening saves this preset for both agents. Models load on the first prompt.")
                    .foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading).padding(5)
        }.disabled(busy)
    }

    private var projectSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Project directory").fontWeight(.medium)
            HStack {
                TextField("Project directory", text: $project, prompt: Text("/absolute/path/to/project"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .help("Type or paste an absolute directory path, or choose a folder")
                    .onSubmit { submit(launch: true) }
                Button("Choose…", action: chooseProject)
            }
            if !projectPath.isEmpty && !absoluteProject {
                Text("Use an absolute path beginning with /.").foregroundStyle(.orange)
            } else {
                Text("The agent runs in this folder with your permissions.")
                    .foregroundStyle(.secondary)
            }
        }.disabled(busy)
    }

    private var serviceSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            if configured {
                Label("local-ai is enabled", systemImage: "checkmark.circle")
                    .fontWeight(.medium)
            } else {
                Toggle("Enable local-ai for OMP and Pi", isOn: $enable)
                    .fontWeight(.medium)
                    .disabled(LibraryStore.readOnly)
                Text("Your choice is applied only when you open the session.")
                    .foregroundStyle(.secondary)
            }
            Text("The login service updates both model lists without changing your defaults. Any local app can use 127.0.0.1:11481 without a password.")
                .foregroundStyle(.secondary)
        }.disabled(busy)
    }

    private func engineName(_ engine: String) -> String {
        RuntimeID(rawValue: engine).map { RuntimeCatalog.descriptor($0).name } ?? engine
    }

    private func discover() async {
        loading = true
        error = nil
        executable = client.executable
        configured = CodingAgentLauncher.configured
        defer { if !Task.isCancelled { loading = false } }
        let task = Task.detached(priority: .userInitiated) { try await AgentModel.discover() }
        do {
            let found = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            try Task.checkCancellation()
            models = found
            if !selectionRestored {
                selectionRestored = true
                if let requested {
                    selectedID = found.first { $0.libraryKey == requested }?.key ?? ""
                    if selectedID.isEmpty {
                        modelNotice = "The requested Library model is not available for coding. Choose another compatible local model explicitly."
                    }
                } else {
                    let saved = UserDefaults.standard.string(forKey: Preference.model) ?? ""
                    selectedID = found.first { $0.key == saved }?.key ?? ""
                    if !saved.isEmpty && selectedID.isEmpty {
                        modelNotice = "Your previous model is no longer available. Choose a compatible local model."
                    }
                }
            } else if !selectedID.isEmpty && !found.contains(where: { $0.key == selectedID }) {
                selectedID = ""
                modelNotice = "The selected model is no longer available. Choose a compatible local model."
            }
            resetSelection()
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
            models = []
            self.error = "Could not inspect local models: \(error.localizedDescription) Try Refresh."
        }
    }

    private func chooseProject() {
        let panel = NSOpenPanel()
        panel.title = "Choose a project directory"
        panel.prompt = "Choose Project"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        if absoluteProject { panel.directoryURL = URL(fileURLWithPath: projectPath, isDirectory: true) }
        if panel.runModal() == .OK, let url = panel.url { project = url.path }
    }

    private func submit(launch: Bool) {
        guard !busy, let source = model, launch ? ready : configured else { return }
        let path = projectPath
        error = nil
        let selectedClient = client
        let selectedThinking = tuning.thinking
        let selectedChoice = choice
        let shouldEnable = !configured && enable
        operation = Task { @MainActor in
            defer { operation = nil }
            do {
                let model = try source.applying(selectedChoice)
                if !launch {
                    try await CodingAgentLauncher.apply(model, enable: false)
                    if let index = models.firstIndex(where: { $0.key == source.key }) { models[index] = model }
                    saved = true
                    return
                }
                try await CodingAgentLauncher.open(client: selectedClient, model: model, project: path,
                                                   thinking: model.reasoning ? selectedThinking : .off,
                                                   enable: shouldEnable)
                try Task.checkCancellation()
                if !LibraryStore.readOnly {
                    let defaults = UserDefaults.standard
                    defaults.set(selectedClient.rawValue, forKey: Preference.client)
                    defaults.set(model.key, forKey: Preference.model)
                    defaults.set(path, forKey: Preference.project)
                }
                close()
            } catch is CancellationError {
            } catch {
                configured = CodingAgentLauncher.configured
                self.error = error.localizedDescription
            }
        }
    }
}

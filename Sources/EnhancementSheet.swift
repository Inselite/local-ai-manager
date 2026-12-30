import AppKit
import SwiftUI

@MainActor extension AppDelegate {
    func showEnhancements(modelKey: String? = nil) {
        guard let window = management?.window, window.attachedSheet == nil else { return }
        let height = min(622, (window.screen?.visibleFrame.height ?? 800) - 110)
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 596, height: height),
                            styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = "Model Enhancements"
        panel.isReleasedWhenClosed = false
        let view = EnhancementSheet(app: self, requested: modelKey) { [weak panel, weak window] in
            if let panel { window?.endSheet(panel) }
        }
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        panel.contentView = host
        window.beginSheet(panel)
    }
}

@MainActor private struct EnhancementSheet: View {
    let app: AppDelegate
    let requested: String?
    let close: () -> Void
    @State private var sources: [EnhancementSource] = []
    @State private var loading = true
    @State private var selectedID = ""
    @State private var selection = EnhancementSelection()
    @State private var adapters = false
    @State private var installed = Set<Int>()
    @State private var present = Set<Int>()
    @State private var removing: Int?
    @State private var operation: Task<Void, Never>?
    @State private var progress = ""
    @State private var error: String?
    @State private var notice: String?
    @State private var estimate: String?
    @State private var problem: String?
    @State private var results: [String] = []
    @State private var comparison = EnhancementSelection.Comparison.single
    @State private var revision = 0
    private struct PreviewKey: Equatable {
        let id: String
        let selection: EnhancementSelection
        let comparison: EnhancementSelection.Comparison
        let revision: Int
    }

    private var source: EnhancementSource? { sources.first { $0.id == selectedID } }
    private var busy: Bool { operation != nil }
    private var needsAdapter: Bool {
        if comparison == .loops { return !installed.isSuperset(of: [2, 3]) }
        return selection.loop.passes.map { !installed.contains($0) } ?? false
    }
    private var ready: Bool { source != nil && problem == nil && estimate != nil && !needsAdapter && !busy && !LibraryStore.readOnly }
    private var command: String { comparison == .single ? "Run Benchmark" : "Compare" }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Model Enhancements").font(.headline)
                Spacer()
                Picker("Section", selection: $adapters) {
                    Text("Configure").tag(false)
                    Text("Loop Adapters").tag(true)
                }.labelsHidden().pickerStyle(.segmented).fixedSize().disabled(busy)
            }.padding(.horizontal, 20).padding(.top, 18)
            if adapters {
                adapterList
            } else if loading {
                ProgressView("Inspecting local checkpoints…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if sources.isEmpty {
                ContentUnavailableView("No compatible checkpoints", systemImage: "cpu", description: Text("Use Qwen4-35B-A3B GGUF with packaged Splash or managed llama.cpp, or a local text model with Rapid-MLX."))
            } else {
                form.disabled(busy)
            }
            VStack(alignment: .leading, spacing: 8) {
                if busy {
                    HStack { ProgressView().controlSize(.small); Text(progress) }
                } else if let error {
                    Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                } else if let notice {
                    Text(notice).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else if !adapters, source != nil {
                    HStack {
                        Text(problem ?? estimate ?? "Checking memory…").monospacedDigit()
                            .foregroundStyle(problem == nil ? Color.secondary : Color.orange)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button { revision += 1 } label: { Image(systemName: "arrow.clockwise") }
                            .buttonStyle(.borderless).accessibilityLabel("Recheck memory").help("Check available memory again")
                    }
                }
                ForEach(results.indices, id: \.self) { i in Text(results[i]).monospacedDigit().textSelection(.enabled) }
                if !adapters && source != nil && !busy && comparison != .loops {
                    Text("Load starts 127.0.0.1:\(String(app.localAPI.port))/v1. Any local app can use it without a password.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    if busy {
                        Button("Cancel Operation") { operation?.cancel(); progress = "Stopping…" }
                    } else {
                        Button("Done", action: close).keyboardShortcut(.cancelAction)
                        Spacer()
                        if !adapters && source != nil {
                            if needsAdapter {
                                Button("Get Loop Adapter…") { adapters = true }
                            } else {
                                Button(command) { run(load: false) }.disabled(!ready)
                                if comparison != .loops {
                                    Button("Load Model") { run(load: true) }.buttonStyle(.borderedProminent).disabled(!ready)
                                }
                            }
                        }
                    }
                }
            }.font(.callout).padding(.horizontal, 20).padding(.bottom, 18)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { await discover() }
        .task(id: PreviewKey(id: selectedID, selection: selection, comparison: comparison, revision: revision)) { await updateEstimate() }
        .onChange(of: selectedID) { _, _ in resetMessages() }
        .onChange(of: adapters) { _, _ in resetMessages() }
        .onChange(of: comparison) { _, _ in resetMessages() }
        .onChange(of: selection) { _, new in
            if comparison == .baseline && new == new.baseline { comparison = .single }
            if comparison == .loops && source.map({ !new.permitsSweep($0) }) == true { comparison = .single }
            resetMessages()
        }
        .onDisappear { operation?.cancel() }
        .alert("Remove the \(removing ?? 0)× adapter?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { n in
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) { adapter("remove", passes: n) }
        } message: { _ in Text("Only the managed adapter will be removed. The base checkpoint and benchmarks stay on disk.") }
    }

    private var form: some View {
        Form {
            Section {
                Picker("Checkpoint", selection: Binding(get: { selectedID }, set: { id in
                    if let item = sources.first(where: { $0.id == id }) { choose(item) }
                })) {
                    if source == nil { Text("Select a supported model").tag("") }
                    ForEach(sources) { item in Text(item.name).tag(item.id) }
                }.lineLimit(1).truncationMode(.middle)
                if let source {
                    Picker("Engine", selection: Binding(get: { selection.engine }, set: { engine in
                        selection = EnhancementSelection(source, engine: engine)
                        comparison = .single
                    })) {
                        ForEach(source.engines, id: \.self) { id in Text(RuntimeCatalog.descriptor(id).name).tag(id) }
                    }
                }
            }
            if let source {
                generation(source)
                memory(source)
                benchmark(source)
            }
        }.formStyle(.grouped).scrollIndicators(.never)
    }

    private func benchmark(_ source: EnhancementSource) -> some View {
        Section {
            HStack {
                Text("Benchmark")
                if selection.engine == .rapidMLX { Text("Quick") }
                else {
                    Picker("Suite", selection: $selection.track) {
                        Text("Quick").tag(BenchmarkTrack.quick)
                        Text("Quality").tag(BenchmarkTrack.quality)
                        Text("Intelligence").tag(BenchmarkTrack.intelligence)
                    }.labelsHidden().frame(width: 112)
                }
                Spacer()
                Picker("Comparison", selection: $comparison) {
                    Text("Single run").tag(EnhancementSelection.Comparison.single)
                    if selection != selection.baseline { Text("With baseline").tag(EnhancementSelection.Comparison.baseline) }
                    if selection.permitsSweep(source) { Text("All loops").tag(EnhancementSelection.Comparison.loops) }
                }.labelsHidden().frame(width: 126)
                Picker("Rounds", selection: $selection.rounds) {
                    ForEach([1, 2, 3, 5], id: \.self) { n in Text(n == 1 ? "1 round" : "\(n) rounds").tag(n) }
                }.labelsHidden().frame(width: 100)
            }
        } footer: {
            switch comparison {
            case .single:
                if selection.track == .intelligence { Text("Reasoning, Dutch, German, native tools, Swift and Python. 1K or more output tokens recommended.") }
                else { Text("Results are saved to Benchmarks. One round is preliminary.") }
            case .baseline: Text("Baseline first: default KV, no loop and no MTP. Other settings stay fixed.")
            case .loops: Text("Off, 2× and 3× in sequence. Only looping changes. Memory check uses 3×.")
            }
        }
    }

    private func generation(_ source: EnhancementSource) -> some View {
        Section {
            let loops = selection.loops(source)
            if loops.count > 1 {
                Picker("Looping", selection: Binding(get: { selection.loop }, set: { mode in
                    selection.loop = mode
                    if mode != .off && selection.engine == .rapidMLX { selection.spec = .off }
                })) {
                    ForEach(loops, id: \.self) { Text($0.title).tag($0) }
                }.pickerStyle(.segmented).disabled(comparison == .loops)
            }
            let specs = selection.speculation(source)
            if selection.engine == .splash {
                LabeledContent("Speculative decoding") {
                    Text(selection.draft == nil ? "DFlash2 · select draft" : "DFlash2 · Qwen4-35B-A3B").foregroundStyle(.secondary).help(selection.draft ?? "Select the local DFlash2 folder")
                    Button("Choose…") {
                        let panel = NSOpenPanel()
                        panel.canChooseFiles = false
                        panel.canChooseDirectories = true
                        panel.prompt = "Select Draft"
                        if panel.runModal() == .OK { selection.draft = panel.url?.path }
                    }
                }
            } else if specs.count == 1 {
                LabeledContent("Speculative decoding", value: selection.spec.title)
            } else {
                Picker("Speculative decoding", selection: $selection.spec) {
                    ForEach(specs, id: \.self) { Text($0.title).tag($0) }
                }
            }
            if BenchmarkSuite.isQwen4(source.metadata.family) {
                Picker("Thinking", selection: $selection.thinking) {
                    Text("Off").tag(BenchmarkSuite.Thinking.off)
                    Text("Low").tag(BenchmarkSuite.Thinking.low)
                    Text("High").tag(BenchmarkSuite.Thinking.high)
                    Text("Extra High").tag(BenchmarkSuite.Thinking.xhigh)
                }.pickerStyle(.segmented)
            }
        } footer: {
            if needsAdapter {
                Text(comparison == .loops ? "Download both fixed adapters in Loop Adapters first." : "Download the \(selection.loop.title) adapter in Loop Adapters before starting.")
            }
            else if selection.loop == .adaptive { Text("Adaptive uses the bundled adapter without speculation or prefix reuse.") }
        }
    }

    private func memory(_ source: EnhancementSource) -> some View {
        Section {
            HStack {
                Text("Context")
                Picker("Context", selection: $selection.context) {
                    ForEach([2048, 4096, 8192, 16384], id: \.self) { Text("\($0 / 1024)K").tag($0) }
                }.labelsHidden().frame(width: 92).onChange(of: selection.context) { _, context in selection.output = min(selection.output, context - 1536) }
                Spacer()
                Text("Output limit")
                Picker("Output limit", selection: $selection.output) {
                    ForEach([256, 512, 1024, 2048].filter { $0 <= selection.context - 1536 }, id: \.self) { Text("\($0) tokens").tag($0) }
                }.labelsHidden().frame(width: 124)
            }
            Picker("KV cache", selection: $selection.kv) {
                ForEach(selection.cacheOptions(source), id: \.self) { Text($0.title).tag($0) }
            }
            if selection.engine == .splash || selection.engine == .llamaCPP {
                HStack {
                    Text("Memory")
                    Picker("Memory", selection: $selection.memory) {
                        Text("Engine default").tag(BenchmarkMemoryMode.standard)
                        if selection.engine == .splash, let bytes = source.metadata.routedExpertBytes, bytes > 0 {
                            Text("Resident experts").tag(BenchmarkMemoryMode.resident)
                            if bytes > 1 << 30 { Text("Stream experts").tag(BenchmarkMemoryMode.streamed) }
                        } else if selection.engine == .llamaCPP && (source.metadata.embeddingTableBytes ?? 0) > 1 << 30 {
                            Text("Mapped embeddings").tag(BenchmarkMemoryMode.mapped)
                        }
                    }.labelsHidden().frame(width: 180)
                    Spacer()
                    if selection.memory == .streamed {
                        Text("Expert cache")
                        Picker("Expert cache", selection: $selection.expertMiB) {
                            ForEach(1...16, id: \.self) { Text("\($0) GiB").tag($0 * 1024) }
                        }.labelsHidden().frame(width: 94)
                    }
                }
            }
        } footer: {
            if selection.engine == .rapidMLX { Text("Context is a request budget, not a hard server memory cap.") }
        }
    }

    private var adapterList: some View {
        Form {
            Section {
                ForEach([2, 3], id: \.self) { passes in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Qwen4 · \(passes) passes").fontWeight(.medium)
                            Text(installed.contains(passes) ? "Installed · checked again at load" : present.contains(passes) ? "Incomplete · remove to reinstall" : "Not installed · about 24 MB").font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if present.contains(passes) {
                            Button("Verify") { adapter("verify", passes: passes) }
                            Button("Remove…", role: .destructive) { removing = passes }
                        } else { Button("Download") { adapter("install", passes: passes) } }
                    }.padding(.vertical, 6)
                }
            } header: { Text("Looped-Qwen4-35B-A3B · v2.2") } footer: {
                Text("Downloads only the selected adapter from Hugging Face. Both files are verified against pinned hashes. Choose the pass count in Configure to enable it. Adaptive mode uses a compatible Rapid-MLX checkpoint’s own adapter.")
            }
            Link("Adapter details and evaluation", destination: URL(string: "https://huggingface.co/sliderforthewin/Looped-Qwen4-35B-A3B")!)
        }.formStyle(.grouped).scrollIndicators(.never).disabled(busy || LibraryStore.readOnly)
    }

    private func resetMessages() { notice = nil; error = nil; results = [] }

    private func choose(_ item: EnhancementSource) {
        selectedID = item.id
        selection = EnhancementSelection(item, engine: item.engines[0])
        comparison = .single
    }

    private func refreshAdapters() {
        installed = Set([2, 3].filter { LoopAdapterStore().installed($0) })
        present = Set([2, 3].filter { LoopAdapterStore().present($0) })
    }

    private func discover() async {
        defer { loading = false }
        refreshAdapters()
        let library = app.model.library?.models ?? [], installs = app.runtimeHub.installations
        do {
            sources = try await Task.detached(priority: .userInitiated) { try EnhancementSource.discover(library, installations: installs) }.value
            if let item = sources.first(where: { $0.key == requested }) ?? (requested == nil ? sources.first : nil) {
                choose(item)
            } else if requested != nil { error = "This model has no supported enhancement path. Choose another local checkpoint." }
        } catch { self.error = error.localizedDescription }
    }

    private func updateEstimate() async {
        estimate = nil; problem = nil
        guard let source else { return }
        let config = selection
        var preview = config
        if comparison == .loops { preview.loop = .three }
        do {
            let plan = try await Task.detached(priority: .utility) { [preview] in try preview.estimate(source) }.value
            guard !Task.isCancelled, selection == config, source.id == selectedID else { return }
            if let choice = plan.advice.choices.first(where: { $0.mode == config.memory }), choice.shortfallBytes > 0 {
                problem = String(format: "Needs %.2f GiB more after reserve. Reduce the context or free memory.", ceil(Double(choice.shortfallBytes) / 1073741824 * 100) / 100)
                return
            }
            let admission = try plan.admit(config.memory)
            estimate = String(format: "Estimated %.1f GiB · %.1f GiB available after reserve", Double(admission.memory.estimatedBytes) / 1073741824, Double(plan.budgetBytes) / 1073741824)
        } catch {
            if !Task.isCancelled && selection == config && source.id == selectedID { problem = error.localizedDescription }
        }
    }

    private func begin(_ title: String, action: @escaping @MainActor () async throws -> Void) {
        guard !busy, !LibraryStore.readOnly else { return }
        resetMessages()
        guard app.model.tuningJob == nil, !app.preparingModel, !app.model.deleting, app.packageOperation == nil,
              !app.model.jobs.busy, app.model.pendingLoads.isEmpty, app.model.pendingSplashStart == nil,
              !app.runtimeHub.busyLocally, !app.model.engineJobs.values.contains(where: { !$0.failed }) else {
            error = "Wait for the current operation to finish."; return
        }
        guard app.localAPI.phase == .stopped else { error = "Stop the local API in Running first."; return }
        app.model.tuningJob = title
        app.pushUpdate()
        progress = title
        operation = Task { @MainActor in
            defer { app.model.tuningJob = nil; app.pushUpdate(); operation = nil }
            do { try await action() }
            catch is CancellationError { notice = "Cancelled. Completed benchmarks remain in history." }
            catch { self.error = error.localizedDescription }
        }
    }

    private func adapter(_ verb: String, passes: Int) {
        begin(verb == "install" ? "Downloading and verifying adapter…" : "Checking adapter…") {
            _ = try await BenchmarkCommand.execute(["adapter", verb, String(passes)])
            refreshAdapters()
            notice = verb == "remove" ? "Adapter removed." : "Verified the \(passes)× adapter."
        }
    }

    private func run(load: Bool) {
        guard let source else { return }
        let config = selection
        let mode: EnhancementSelection.Comparison = load ? .single : comparison
        begin(load ? "Checking launch settings…" : "Preparing benchmark…") {
            try source.requireCurrent(app)
            let trials = config.trials(mode)
            let plans = try await Task.detached(priority: .userInitiated) { try trials.map { try $0.plan(source) } }.value
            try Task.checkCancellation()
            try source.requireCurrent(app)
            if load {
                let selection = try ServingSelection(workload: "general", options: [:])
                app.model.tuningJob = nil
                try app.requestLocalAPI(selection: selection, warm: true, port: app.localAPI.port, plan: plans[0])
                close()
                app.showManager(.running)
                return
            }
            let history = BenchmarkHistory(directory: URL(fileURLWithPath: AppPaths.stateDir))
            var baseline: BenchmarkRecord?
            for (index, plan) in plans.enumerated() {
                try Task.checkCancellation()
                try source.requireCurrent(app)
                let label = mode == .loops ? "Loop \(trials[index].loop.title)" : (mode == .baseline && index == 0 ? "Baseline" : "Selection")
                progress = "\(label) · \(index + 1) of \(plans.count)…"
                let result = try await history.record { try await BenchmarkCommand.run(plan) }
                if let baseline {
                    guard mode == .loops ? EnhancementSelection.matchedLoops(baseline, result) : EnhancementSelection.matched(baseline, result) else {
                        results = []
                        throw RuntimeError("The checkpoint, runtime or settings changed. Results are saved separately and cannot be compared.")
                    }
                } else { baseline = result }
                results.append(summary(label, result))
            }
            notice = "Saved to Benchmarks. Compare correctness before speed."
        }
    }

    private func summary(_ label: String, _ record: BenchmarkRecord) -> String {
        let s = record.summary
        let ms = s.medianAnswerMS.map { String(format: "%.0f ms", $0) } ?? "—"
        let memory = s.observedBytes.map { String(format: "%.1f GiB", Double($0) / 1073741824) } ?? "—"
        return "\(label): \(s.correct)/\(s.attempted) strict · \(s.scores.correctContent) content · \(s.scores.validFormat) format · \(ms) · \(memory)"
    }
}

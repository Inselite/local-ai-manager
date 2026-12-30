import AppKit
import SwiftUI

@MainActor
final class RecommendationsPane: NSView {
    private let model: RecommendationsPaneModel

    init(history: BenchmarkHistory, openBenchmarks: @escaping () -> Void) {
        model = RecommendationsPaneModel(history: history, openBenchmarks: openBenchmarks)
        super.init(frame: .zero)
        let content = NSHostingView(rootView: RecommendationsPaneContent(model: model))
        content.sizingOptions = []
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.topAnchor.constraint(equalTo: topAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Use init(history:openBenchmarks:)") }

    func refresh() { model.refresh() }
    func suspend() { model.suspend() }

    #if PANEL_TESTS
    func displayPreview(_ report: BenchmarkRecommendation.Report) {
        model.displayPreview(report)
    }
    #endif
}

@MainActor
private final class RecommendationsPaneModel: ObservableObject {
    enum Phase {
        case idle
        case loading
        case ready(BenchmarkRecommendation.Report)
        case failed(String)
    }

    @Published private(set) var workload = BenchmarkRecommendation.Workload.general
    @Published private(set) var priority = BenchmarkRecommendation.Priority.speed
    @Published private(set) var preference: BenchmarkRecommendation.Preference
    @Published private(set) var engine = "auto"
    @Published private(set) var context = 2_048
    @Published private(set) var phase = Phase.idle
    @Published private(set) var copyFeedback: String?

    let openBenchmarks: () -> Void
    private let history: BenchmarkHistory
    private var worker: Task<BenchmarkRecommendation.Report, Error>?
    private var completion: Task<Void, Never>?
    private var generation: UInt64 = 0
    private var active = false

    init(history: BenchmarkHistory, openBenchmarks: @escaping () -> Void) {
        self.history = history
        self.openBenchmarks = openBenchmarks
        preference = (UserDefaults.standard.object(forKey: "preferUncensored") as? Bool ?? true)
            ? .uncensored : .neutral
    }

    func selectWorkload(_ value: BenchmarkRecommendation.Workload) {
        guard workload != value else { return }
        let wasRetrieval = workload == .retrieval
        workload = value
        if value == .retrieval { context = 32_768 }
        else if wasRetrieval { context = 2_048 }
        selectionChanged()
    }

    func selectPriority(_ value: BenchmarkRecommendation.Priority) {
        guard priority != value else { return }
        priority = value
        selectionChanged()
    }

    func selectPreference(_ value: BenchmarkRecommendation.Preference) {
        guard preference != value else { return }
        UserDefaults.standard.set(value == .uncensored, forKey: "preferUncensored")
        preference = value
        selectionChanged()
    }

    func selectEngine(_ value: String) {
        guard engine != value else { return }
        engine = value
        selectionChanged()
    }

    func selectContext(_ value: Int) {
        guard context != value else { return }
        context = value
        selectionChanged()
    }

    private func selectionChanged() {
        copyFeedback = nil
        if active { refresh() }
        else { phase = .idle }
    }

    func refresh() {
        suspend()
        preference = (UserDefaults.standard.object(forKey: "preferUncensored") as? Bool ?? true) ? .uncensored : .neutral
        active = true
        copyFeedback = nil
        let request: BenchmarkRecommendation.Request
        do {
            request = try .init(workload.rawValue, options: [
                "--context": String(context), "--priority": priority.rawValue,
                "--prefer": preference.rawValue, "--engine": engine
            ])
        } catch {
            phase = .failed(error.localizedDescription)
            return
        }
        phase = .loading
        let ticket = generation
        let history = history
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let records = try history.read()
            try Task.checkCancellation()
            return try await BenchmarkRecommendation.current(request, records: records)
        }
        self.worker = worker
        completion = Task { [weak self] in
            do {
                let report = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                guard !Task.isCancelled, let self,
                      self.active, self.generation == ticket else { return }
                self.phase = .ready(report)
                self.worker = nil
                self.completion = nil
            } catch {
                guard !Task.isCancelled, let self,
                      self.active, self.generation == ticket else { return }
                self.phase = .failed(error.localizedDescription)
                self.worker = nil
                self.completion = nil
            }
        }
    }

    func suspend() {
        active = false
        generation &+= 1
        worker?.cancel()
        completion?.cancel()
        worker = nil
        completion = nil
    }

    func copy(_ command: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        copyFeedback = pasteboard.setString(command, forType: .string)
            ? "Server command copied." : "Could not copy the command to the clipboard."
    }

    #if PANEL_TESTS
    func displayPreview(_ report: BenchmarkRecommendation.Report) {
        suspend()
        workload = report.request.workload
        priority = report.request.priority
        preference = report.request.preference
        engine = report.request.engine?.rawValue ?? "auto"
        context = report.request.context
        copyFeedback = nil
        phase = .ready(report)
    }
    #endif
}

@MainActor
private struct RecommendationsPaneContent: View {
    @ObservedObject var model: RecommendationsPaneModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                selection
                Divider()
                switch model.phase {
                case .idle:
                    message("Choose what you need", symbol: "slider.horizontal.3",
                            detail: "Refresh to compare measured configurations on this Mac.")
                case .loading:
                    HStack(spacing: 12) {
                        ProgressView().controlSize(.small)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Checking measured configurations…")
                            Text("Reading benchmark evidence and checking current memory headroom.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                case .failed(let reason):
                    message("Recommendations unavailable", symbol: "exclamationmark.triangle",
                            detail: reason)
                    Text("No settings were changed.")
                        .font(.callout).foregroundStyle(.secondary)
                    HStack {
                        Button("Try Again", action: model.refresh)
                        benchmarksButton
                    }
                case .ready(let report):
                    reportContent(report)
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 18)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.never, axes: .vertical)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var selection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .bottom, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    controlLabel("Workload")
                    Picker("Workload", selection: Binding(get: { model.workload }, set: model.selectWorkload)) {
                        ForEach(BenchmarkRecommendation.Workload.allCases, id: \.rawValue) { workload in
                            Text(RecommendationPaneFormat.workload(workload)).tag(workload)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                VStack(alignment: .leading, spacing: 6) {
                    controlLabel("Optimize for")
                    Picker("Optimize for", selection: Binding(get: { model.priority }, set: model.selectPriority)) {
                        Text("Performance").tag(BenchmarkRecommendation.Priority.speed)
                        Text("Memory Saver").tag(BenchmarkRecommendation.Priority.memory)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
            }
            DisclosureGroup {
                advancedOptions
            } label: {
                HStack {
                    Text("Options")
                    Spacer()
                    Text(model.engine == "auto" ? "Automatic" : model.engine)
                    Text("·")
                    Text("\(model.context.formatted()) tokens")
                    if model.preference == .uncensored { Text("· Prefer Uncensored") }
                }
                .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var advancedOptions: some View {
        VStack(alignment: .leading, spacing: 12) {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
                GridRow {
                    controlLabel("Variant")
                    Picker("Variant preference", selection: Binding(get: { model.preference }, set: model.selectPreference)) {
                        Text("Prefer Uncensored").tag(BenchmarkRecommendation.Preference.uncensored)
                        Text("Neutral").tag(BenchmarkRecommendation.Preference.neutral)
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                GridRow {
                    controlLabel("Engine")
                    Picker("Engine", selection: Binding(get: { model.engine }, set: model.selectEngine)) {
                        Text("All Measured Engines").tag("auto")
                        ForEach([RuntimeID.splash, .llamaCPP, .ollama, .mlx, .rapidMLX], id: \.rawValue) { engine in
                            Text(RecommendationPaneFormat.engine(engine)).tag(engine.rawValue)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                GridRow {
                    controlLabel(model.workload == .retrieval ? "Exact input" : "Context")
                    Picker(model.workload == .retrieval ? "Exact retrieval input" : "Requested context",
                           selection: Binding(get: { model.context }, set: model.selectContext)) {
                        ForEach(contextChoices, id: \.self) { size in
                            Text("\(size.formatted()) tokens").tag(size)
                        }
                    }
                    .labelsHidden()
                    .monospacedDigit()
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Text("Labeled variants get preference within 10% of the best eligible result. Labels don’t guarantee behavior.")
                .font(.caption).foregroundStyle(.secondary)
            if model.workload == .retrieval {
                Text("Retrieval requires evidence for this exact input length, not just a large context window.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var contextChoices: [Int] {
        if model.workload == .retrieval { return QualityRetrieval.targets }
        let standard = [2_048, 4_096, 8_192, 16_384, 32_768, 65_536, 67_584]
        return standard.contains(model.context) ? standard : (standard + [model.context]).sorted()
    }

    @ViewBuilder
    private func reportContent(_ report: BenchmarkRecommendation.Report) -> some View {
        if let winner = report.recommendation {
            VStack(alignment: .leading, spacing: 16) {
                Label("Recommended for this Mac", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.tint).font(.headline).accessibilityAddTraits(.isHeader)
                optionIdentity(winner)
                settings(winner)
                HStack(alignment: .top, spacing: 18) {
                    metric("Tasks passed", "\(winner.evidence.passed) of \(winner.evidence.expected)")
                    metric("Median round", RecommendationPaneFormat.time(winner.evidence.medianRoundMS))
                    metric("Memory required", RecommendationPaneFormat.bytes(winner.requiredBytes))
                }
                if winner.evidence.rounds == 1 {
                    Text("Preliminary result from one measured round.").font(.callout).foregroundStyle(.secondary)
                }
                serverCommand(report, winner: winner)
            }
            .padding(18)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            DisclosureGroup("Measurement details") {
                VStack(alignment: .leading, spacing: 16) {
                    Text(report.explanation).font(.callout).foregroundStyle(.secondary)
                    details(winner, request: report.request)
                    memoryPlan(winner, report: report)
                }.padding(.top, 12)
            }
        } else {
            let empty = report.excluded.isEmpty && report.alternatives.isEmpty
            message(empty ? "No benchmark evidence yet" : "No configuration fits right now",
                    symbol: empty ? "chart.bar.xaxis" : "line.3.horizontal.decrease.circle",
                    detail: report.explanation)
            if let reason = report.pauseReason, reason != report.explanation {
                Text(reason).font(.callout).foregroundStyle(.secondary)
            }
            Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 9) {
                fact("Available after reserve", RecommendationPaneFormat.bytes(report.budgetBytes))
                fact("System reserve", RecommendationPaneFormat.bytes(report.reserveBytes))
            }
            benchmarksButton
        }

        if !report.alternatives.isEmpty {
            Divider()
            VStack(alignment: .leading, spacing: 14) {
                heading("Alternatives · \(report.alternatives.count)")
                ForEach(Array(report.alternatives.enumerated()), id: \.offset) { _, option in
                    optionDisclosure(option, request: report.request, excluded: false)
                }
            }
        }
        if !report.excluded.isEmpty {
            Divider()
            VStack(alignment: .leading, spacing: 14) {
                heading("Excluded configurations · \(report.excluded.count)")
                ForEach(Array(report.excluded.enumerated()), id: \.offset) { _, option in
                    optionDisclosure(option, request: report.request, excluded: true)
                }
            }
        }
        if !report.detectedWithoutSuite.isEmpty {
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                heading("More measurements needed")
                Text(report.detectedWithoutSuite.map(RecommendationPaneFormat.engine).joined(separator: ", "))
                Text("Detected locally, but without measurements from this workload’s benchmark suite.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        Divider()
        VStack(alignment: .leading, spacing: 10) {
            Text("Recommendations cover only the selected benchmark tasks. They do not establish general model capabilities. Nothing is started or changed here.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.callout).foregroundStyle(.secondary)
            Text(value).font(.system(size: 20, weight: .semibold)).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func optionIdentity(_ option: BenchmarkRecommendation.Option) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(RecommendationPaneFormat.checkpoint(option))
                .font(.system(size: 17, weight: .semibold))
                .lineLimit(1).truncationMode(.middle)
                .help(RecommendationPaneFormat.checkpoint(option))
            Text("\(RecommendationPaneFormat.engine(option.configuration.engine)) · \(RecommendationPaneFormat.variant(option.configuration.variant)) · \(option.quantization)")
                .font(.callout).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle)
                .help("\(RecommendationPaneFormat.engine(option.configuration.engine)) · \(RecommendationPaneFormat.variant(option.configuration.variant)) · \(option.quantization)")
        }
    }

    @ViewBuilder private func settings(_ option: BenchmarkRecommendation.Option) -> some View {
        if let policy = option.configuration.settings {
            let mode = option.configuration.memoryMode.rawValue.capitalized
            let cache = option.configuration.expertCacheMiB.map { " · \($0) MiB" } ?? ""
            let tuning = policy.enhancement.map { $0.label + " · " } ?? ""
            Text("\(tuning)Thinking \(policy.thinking.rawValue) · \(mode)\(cache)")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func details(_ option: BenchmarkRecommendation.Option,
                         request: BenchmarkRecommendation.Request) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 9) {
            fact("Median round", RecommendationPaneFormat.time(option.evidence.medianRoundMS))
            fact("Measured rounds", option.evidence.rounds.formatted())
            fact("Evidence", option.evidence.suites.map { "Suite \($0)" }.joined(separator: ", "))
            if let cap = option.configuration.settings?.maxTokens { fact("Output limit", "\(cap.formatted()) tokens") }
            fact("Tasks passed", "\(option.evidence.passed.formatted()) of \(option.evidence.expected.formatted())")
            fact(request.workload == .retrieval ? "Exact requested input" : "Requested context",
                 "\(request.context.formatted()) tokens")
            fact("Measured window", "\(option.configuration.context.formatted()) tokens")
            fact("Checkpoint SHA-256", option.configuration.modelSHA256, truncate: true)
            fact("Last measured", option.lastMeasured.formatted(date: .abbreviated, time: .shortened))
        }
    }

    private func memoryPlan(_ winner: BenchmarkRecommendation.Option,
                            report: BenchmarkRecommendation.Report) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            heading("Memory plan")
            Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 9) {
                fact("Required memory", RecommendationPaneFormat.bytes(winner.requiredBytes))
                fact("Estimated memory", RecommendationPaneFormat.bytes(winner.estimatedBytes))
                fact("Largest observation", winner.observedBytes == 0 ? "Not reported" : RecommendationPaneFormat.bytes(winner.observedBytes))
                fact("Available after reserve", RecommendationPaneFormat.bytes(report.budgetBytes))
                fact("System reserve", RecommendationPaneFormat.bytes(report.reserveBytes))
                fact("Measured mode", winner.configuration.memoryMode.rawValue.capitalized)
                if let cache = winner.configuration.expertCacheMiB {
                    fact("Expert cache", "\(cache.formatted()) MiB")
                }
                if let settings = winner.configuration.settings, let option = settings.enhancement {
                    fact("Enhancements", option.label)
                    fact("Thinking", settings.thinking.rawValue)
                }
                if let loops = winner.configuration.loopOverride {
                    fact("Inference loops", loops.formatted())
                }
                if let draft = winner.draft { fact("Draft checkpoint", draft, truncate: true) }
                if let digest = winner.configuration.draftSHA256 {
                    fact("Draft SHA-256", digest, truncate: true)
                }
            }
            Text("Required memory is the greater of the estimate and reported memory. Available memory excludes the system reserve.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func optionDisclosure(_ option: BenchmarkRecommendation.Option,
                                  request: BenchmarkRecommendation.Request, excluded: Bool) -> some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 12) {
                if excluded {
                    ForEach(Array(option.exclusions.enumerated()), id: \.offset) { _, reason in
                        Label(reason, systemImage: "minus.circle")
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                details(option, request: request)
                Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 9) {
                    fact("Required memory", RecommendationPaneFormat.bytes(option.requiredBytes))
                    fact("Measured mode", option.configuration.memoryMode.rawValue.capitalized)
                    if let shortfall = option.shortfallBytes {
                        fact("Memory shortfall", RecommendationPaneFormat.bytes(shortfall))
                    }
                }
            }
            .padding(.top, 10)
            .padding(.bottom, 4)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(RecommendationPaneFormat.checkpoint(option))
                    .lineLimit(1).truncationMode(.middle)
                    .help(RecommendationPaneFormat.checkpoint(option))
                Text("\(RecommendationPaneFormat.engine(option.configuration.engine)) · \(RecommendationPaneFormat.variant(option.configuration.variant)) · \(option.quantization)")
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                settings(option)
                if excluded, let reason = option.exclusions.first {
                    Text(reason).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(2).help(option.exclusions.joined(separator: "\n"))
                } else {
                    Text(request.priority == .memory
                         ? RecommendationPaneFormat.bytes(option.requiredBytes) + " required"
                         : RecommendationPaneFormat.time(option.evidence.medianRoundMS) + " per task round")
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
            }
        }
    }

    @ViewBuilder
    private func serverCommand(_ report: BenchmarkRecommendation.Report,
                               winner: BenchmarkRecommendation.Option) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let command = RecommendationPaneFormat.serverCommand(report, winner: winner) {
                HStack {
                    Button("Copy Server Command", systemImage: "doc.on.doc") { model.copy(command) }
                        .buttonStyle(.borderedProminent)
                    benchmarksButton
                }
                if let feedback = model.copyFeedback {
                    Text(feedback).font(.callout).foregroundStyle(.secondary)
                        .accessibilityLabel(feedback)
                }
                DisclosureGroup("Server command") {
                    Text(command)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 8)
                    Text("Running the command checks memory and eligibility again. Copying it does not start a server.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text("The current app executable could not be located, so a server command cannot be copied.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var benchmarksButton: some View {
        Button("Open Benchmarks", systemImage: "chart.bar.xaxis", action: model.openBenchmarks)
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
    }

    private func controlLabel(_ title: String) -> some View {
        Text(title).foregroundStyle(.secondary).frame(width: 94, alignment: .leading)
    }

    private func fact(_ label: String, _ value: String, truncate: Bool = false) -> some View {
        GridRow(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.secondary)
            Text(value)
                .monospacedDigit()
                .lineLimit(truncate ? 1 : nil)
                .truncationMode(.middle)
                .help(value)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .multilineTextAlignment(.trailing)
        }
        .accessibilityElement(children: .combine)
    }

    private func message(_ title: String, symbol: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol).font(.system(size: 22)).foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 7) {
                heading(title)
                Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private enum RecommendationPaneFormat {
    static func workload(_ workload: BenchmarkRecommendation.Workload) -> String {
        switch workload {
        case .general: return "Everyday Use"
        case .intelligence: return "Intelligence"
        case .reasoning: return "Reasoning"
        case .multilingual: return "Multilingual"
        case .chat: return "Conversation"
        case .coding: return "Coding"
        case .swift: return "Swift Development"
        case .python: return "Python Development"
        case .tools: return "Tool Use"
        case .agent: return "Agent Workflows"
        case .json: return "Structured JSON"
        case .invoices: return "Invoice Processing"
        case .documents: return "Document Processing"
        case .business: return "Business Tasks"
        case .retrieval: return "Long-Context Retrieval"
        case .quick: return "Quick Benchmark Tasks"
        case .routing: return "Request Routing"
        }
    }

    static func engine(_ engine: RuntimeID) -> String {
        switch engine {
        case .splash: return "Splash"
        case .llamaCPP: return "llama.cpp"
        case .ollama: return "Ollama"
        case .mlx: return "MLX"
        default: return engine.rawValue
        }
    }

    static func variant(_ variant: BenchmarkVariant) -> String {
        variant == .unspecified ? "Variant unspecified" : variant.rawValue.capitalized
    }

    static func checkpoint(_ option: BenchmarkRecommendation.Option) -> String {
        option.model ?? "\(option.family) · \(option.configuration.modelSHA256.prefix(12))"
    }

    static func bytes(_ value: UInt64?) -> String {
        guard let value else { return "Not available" }
        return String(format: "%.2f GiB", Double(value) / 1_073_741_824)
    }

    static func time(_ milliseconds: Double?) -> String {
        guard let milliseconds, milliseconds.isFinite else { return "Not available" }
        return String(format: "%.2f s", milliseconds / 1_000)
    }

    static func serverCommand(_ report: BenchmarkRecommendation.Report,
                              winner: BenchmarkRecommendation.Option) -> String? {
        guard let executable = Bundle.main.executableURL?.path, !executable.isEmpty else { return nil }
        let request = report.request
        let arguments = [
            executable, "--benchmark", "serve", request.workload.rawValue,
            "--preset", request.priority == .memory ? "memory-saver" : "performance",
            "--engine", winner.configuration.engine.rawValue,
            "--model-sha256", winner.configuration.modelSHA256,
            "--context", String(request.context), "--prefer", request.preference.rawValue
        ]
        return arguments.map(shellQuote).joined(separator: " ")
    }

    private static func shellQuote(_ argument: String) -> String {
        let safe = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_@%+=:,./-"
        if !argument.isEmpty && argument.allSatisfy({ safe.contains($0) }) { return argument }
        return "'" + argument.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }
}

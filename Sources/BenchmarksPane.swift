import AppKit
import SwiftUI

/// A read-only view of completed measurements. Refresh never starts a runtime.
@MainActor
final class BenchmarksPane: NSView {
    private let model: BenchmarksPaneModel

    init(history: BenchmarkHistory) {
        model = BenchmarksPaneModel(history: history)
        super.init(frame: .zero)
        let host = NSHostingView(rootView: BenchmarksPaneContent(model: model))
        host.sizingOptions = []
        host.translatesAutoresizingMaskIntoConstraints = false
        addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: leadingAnchor),
            host.trailingAnchor.constraint(equalTo: trailingAnchor),
            host.topAnchor.constraint(equalTo: topAnchor),
            host.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) { nil }

    func refresh() { model.refresh() }
    func suspend() { model.suspend() }
}

private struct BenchmarksRun: Identifiable {
    let id: Int
    let record: BenchmarkRecord
    let summary: BenchmarkRecord.Summary
}

private struct BenchmarksGroup: Identifiable {
    let id: Int
    let conditions: BenchmarkRecord.Conditions
    let label: String
    let suite: String
    let runs: [BenchmarksRun]
}

private struct BenchmarksExternalRun: Identifiable {
    let id: Int
    let record: ExternalBenchmarks.Record
    let passed: Int
    let medianMS: Double?
}

// Immutable values cross back from the detached, cancellable history reader.
private struct BenchmarksSnapshot: @unchecked Sendable {
    var groups: [BenchmarksGroup] = []
    var external: [BenchmarksExternalRun] = []
    var localError: String?
    var externalError: String?
    var inventoryError: String?
}

private enum BenchmarksReader {
    static func load(_ history: BenchmarkHistory) async -> BenchmarksSnapshot {
        var result = BenchmarksSnapshot()
        do {
            try Task.checkCancellation()
            let records = try history.read().sorted { $0.date > $1.date }
            var inventory = BenchmarkInventory()
            do {
                try inventory.resolveCache(records, ollama: LibraryScanner.ollamaModelsDir, hub: AppDelegate.hfHubDir)
            } catch is CancellationError { return result }
            catch { result.inventoryError = "Some cached model names could not be resolved. Digests still identify the recorded models." }
            try Task.checkCancellation()
            let grouped = Dictionary(grouping: records, by: \.conditions).values.sorted {
                ($0.first?.date ?? .distantPast) > ($1.first?.date ?? .distantPast)
            }
            result.groups = grouped.enumerated().compactMap { index, records in
                guard let first = records.first else { return nil }
                let digest = first.conditions.modelSHA256
                let names = Set((inventory.models[digest] ?? []).map(\.label)).sorted()
                let fallback = "\(first.metadata.family) · \(first.metadata.quantization)"
                return BenchmarksGroup(id: index, conditions: first.conditions,
                                       label: names.first ?? fallback,
                                       suite: BenchmarksFormat.suite(first.conditions.suite),
                                       runs: records.enumerated().map {
                                           BenchmarksRun(id: $0.offset, record: $0.element, summary: $0.element.summary)
                                       })
            }
        } catch is CancellationError { return result }
        catch { result.localError = error.localizedDescription }
        do {
            try Task.checkCancellation()
            // Deliberately use the separate external-history reader and its validation.
            let data = try await ExternalBenchmarks.execute(["history"], history: history)
            try Task.checkCancellation()
            let records = try JSONDecoder().decode([ExternalBenchmarks.Record].self, from: data)
            result.external = records.sorted { $0.timestamp > $1.timestamp }.enumerated().map {
                BenchmarksExternalRun(id: $0.offset, record: $0.element,
                                      passed: $0.element.samples.filter { $0.verdict == .passed }.count,
                                      medianMS: BenchmarkRecord.median($0.element.samples.map(\.elapsedMS)))
            }
        } catch is CancellationError { return result }
        catch { result.externalError = error.localizedDescription }
        return result
    }
}

@MainActor
private final class BenchmarksPaneModel: ObservableObject {
    @Published var snapshot = BenchmarksSnapshot()
    @Published var loading = false
    @Published var revision = 0
    private let history: BenchmarkHistory
    private var task: Task<Void, Never>?
    private var generation = UUID()

    init(history: BenchmarkHistory) { self.history = history }

    func refresh() {
        task?.cancel()
        let token = UUID()
        generation = token
        loading = true
        let history = history
        task = Task { [weak self] in
            let reader = Task.detached(priority: .userInitiated) { await BenchmarksReader.load(history) }
            let snapshot = await withTaskCancellationHandler {
                await reader.value
            } onCancel: {
                reader.cancel()
            }
            guard !Task.isCancelled, let self, self.generation == token else { return }
            self.snapshot = snapshot
            self.loading = false
            self.revision += 1
            self.task = nil
        }
    }

    func suspend() {
        generation = UUID()
        task?.cancel()
        task = nil
        loading = false
    }

    deinit { task?.cancel() }
}

private enum BenchmarksFormat {
    static func suite(_ version: Int) -> String {
        switch version {
        case 1, 2: return "Quick"
        case 3: return "Quality"
        case 4: return "Retrieval"
        case 5: return "Intelligence"
        default: return "Other"
        }
    }

    static func duration(_ milliseconds: Double?) -> String {
        guard let milliseconds, milliseconds.isFinite, milliseconds >= 0 else { return "—" }
        if milliseconds < 1_000 { return String(format: "%.0f ms", milliseconds) }
        return String(format: "%.2f s", milliseconds / 1_000)
    }

    static func number(_ number: Double?) -> String {
        guard let number, number.isFinite else { return "—" }
        return String(format: "%.1f", number)
    }

    static func bytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .memory)
    }

    static func task(_ name: String) -> String {
        switch name {
        case "invoiceSchema": return "Invoice · schema control"
        case "invoiceNL": return "Dutch invoice"
        case "documentNL": return "Dutch document"
        case "tools": return "Tool workflow"
        case "conversation": return "Conversation"
        case "swift": return "Swift"
        case "python": return "Python"
        case "schedule": return "Delivery order"
        case "allocation": return "Box allocation"
        case "dispatchNL": return "Dutch dispatch"
        case "returnsDE": return "German returns"
        case "routing": return "Routing"
        case "retrieval": return "Retrieval"
        default:
            if name.hasPrefix("retrieval"), let target = Int(name.dropFirst("retrieval".count)) {
                return "Retrieval · \(target.formatted()) tokens"
            }
            return name
        }
    }

    static func outcome(_ name: String) -> String {
        switch name {
        case "passed": return "Passed"
        case "wrongAnswer": return "Wrong answer"
        case "invalidFormat": return "Invalid format"
        case "tokenLimit": return "Token limit"
        case "missingFinalAnswer": return "Missing final answer"
        case "toolMismatch": return "Tool mismatch"
        case "rejectedCode": return "Code rejected"
        case "unavailable": return "Unavailable"
        case "countMismatch": return "Count mismatch"
        case "inconsistent": return "Inconsistent"
        default: return name
        }
    }

    static func quoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    @MainActor static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    static func command(_ arguments: String) -> String {
        let executable = Bundle.main.executableURL?.path ?? CommandLine.arguments[0]
        return quoted(executable) + " --benchmark " + arguments
    }
}

@MainActor
private struct BenchmarksPaneContent: View {
    @ObservedObject var model: BenchmarksPaneModel
    @State private var track = "Local"
    @State private var suite = "All suites"
    @State private var groupID: Int?
    @State private var runID: Int?
    @State private var externalID: Int?

    private var groups: [BenchmarksGroup] {
        model.snapshot.groups.filter { suite == "All suites" || $0.suite == suite }
    }
    private var group: BenchmarksGroup? {
        groups.first { $0.id == groupID } ?? groups.first
    }
    private var run: BenchmarksRun? {
        group?.runs.first { $0.id == runID } ?? group?.runs.first
    }
    private var external: BenchmarksExternalRun? {
        model.snapshot.external.first { $0.id == externalID } ?? model.snapshot.external.first
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                controls
                if model.loading {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Reading saved results…").font(.callout).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
                if track == "Local" { localContent } else { externalContent }
            }
            .padding(.horizontal, 24)
            .padding(.top, 18)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.never, axes: .vertical)
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: suite) { _, _ in groupID = nil; runID = nil }
        .onChange(of: groupID) { _, _ in runID = nil }
        .onChange(of: model.revision) { _, _ in groupID = nil; runID = nil; externalID = nil }
    }

    private var controls: some View {
        HStack(spacing: 16) {
            Picker("Report source", selection: $track) {
                Text("Local measurements").tag("Local")
                Text("External reports").tag("External")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 350)
            Spacer(minLength: 0)
            Menu {
                Button("Copy History Command") { BenchmarksFormat.copy(BenchmarksFormat.command(track == "Local" ? "history" : "external history")) }
                if track == "Local" {
                    Button("Copy Comparison Command") { BenchmarksFormat.copy(BenchmarksFormat.command("compare")) }
                }
            } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Copy read-only benchmark commands")
            .accessibilityLabel("Benchmark commands")
        }
    }

    @ViewBuilder private var localContent: some View {
        if let error = model.snapshot.localError {
            errorView("Couldn’t read local measurements", error: error)
        } else if model.snapshot.groups.isEmpty && !model.loading {
            emptyLocal
        } else if !model.snapshot.groups.isEmpty {
            HStack {
                Text("Compare matched runs").font(.system(size: 15, weight: .semibold))
                Spacer()
                Picker("Suite", selection: $suite) {
                    ForEach(["All suites", "Quick", "Quality", "Intelligence", "Retrieval", "Other"], id: \.self) { Text($0).tag($0) }
                }
                .fixedSize()
            }
            if let group {
                comparison(group)
                if let run {
                    loopComparison(run)
                    BenchmarksRunDetail(run: run)
                }
            } else {
                Text("No saved measurements for this suite.")
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 16)
            }
            if let note = model.snapshot.inventoryError {
                Label(note, systemImage: "info.circle")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var emptyLocal: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("No measurements yet", systemImage: "stopwatch")
                .font(.system(size: 17, weight: .semibold))
            Text("Use Running → Enhancements to benchmark a cached model. This page never loads a model or runs a workload.")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 8) {
                Text("Quick checks speed and strict answers. Quality checks workflows and code. Intelligence adds reasoning and multilingual tasks. Retrieval tests longer inputs.")
                Text("Comparisons keep the model digest, suite, settings and machine conditions together. Results from different conditions are not ranked against each other.")
            }
            .font(.callout).foregroundStyle(.secondary)
            Button("Copy Cached Model List Command", systemImage: "doc.on.doc") {
                BenchmarksFormat.copy(BenchmarksFormat.command("list"))
            }
            .help("Copies a read-only command. Run it in Terminal to find available local benchmark models.")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 20)
    }

    @ViewBuilder private func loopComparison(_ selected: BenchmarksRun) -> some View {
        let rows = matchingLoops(selected)
        if rows.count > 1 {
            VStack(alignment: .leading, spacing: 8) {
                Text("Loop comparison").font(.headline)
                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
                    GridRow {
                        Text("Loop"); Text("Strict"); Text("Content"); Text("Format"); Text("Answer"); Text("Memory")
                    }.foregroundStyle(.secondary)
                    ForEach(rows, id: \.0) { mode, row in
                        GridRow {
                            Text(mode.title)
                            Text("\(row.correct)/\(row.attempted)")
                            Text("\(row.scores.correctContent)/\(row.attempted)")
                            Text("\(row.scores.validFormat)/\(row.attempted)")
                            Text(BenchmarksFormat.duration(row.medianAnswerMS))
                            Text(row.observedBytes.map(BenchmarksFormat.bytes) ?? "—")
                        }
                    }
                }.monospacedDigit().font(.callout)
                Text("Selected run and latest matches with only looping changed. Memory is the largest observation, not a system peak.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func matchingLoops(_ selected: BenchmarksRun) -> [(ModelEnhancement.Loop, BenchmarkRecord.Summary)] {
        guard let mode = selected.record.conditions.settings?.enhancement?.loop, mode != .adaptive else { return [] }
        var rows = [mode: selected.summary]
        for group in groups {
            guard let other = group.conditions.settings?.enhancement?.loop, other != mode else { continue }
            if let run = group.runs.first(where: { EnhancementSelection.matchedLoops(selected.record, $0.record) }),
               rows[other].map({ $0.date < run.summary.date }) ?? true { rows[other] = run.summary }
        }
        return ModelEnhancement.Loop.allCases.compactMap { key in rows[key].map { (key, $0) } }
    }

    private func comparison(_ group: BenchmarksGroup) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Matched conditions", selection: Binding(get: { group.id }, set: { groupID = $0 })) {
                ForEach(groups) { entry in
                    let loop = entry.conditions.settings?.enhancement.map { " · Loop " + $0.loop.title } ?? ""
                    Text("\(entry.suite)\(loop) · \(entry.conditions.context.formatted()) context · \(entry.label) · \(entry.runs.first?.record.date.formatted(date: .abbreviated, time: .shortened) ?? "")")
                        .tag(entry.id)
                }
            }
            .labelsHidden()
            .help("Choose a model and exact set of benchmark conditions")
            Text(group.label)
                .font(.headline).lineLimit(1).truncationMode(.middle).help(group.label)
            if let settings = group.conditions.settings, let option = settings.enhancement {
                Text("\(option.label) · Thinking \(settings.thinking.rawValue) · \((group.conditions.memoryMode ?? .standard).rawValue)")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Text("\(group.suite) · \(group.conditions.context.formatted()) context · \(group.conditions.rounds) round\(group.conditions.rounds == 1 ? "" : "s") · \(group.runs.count) saved run\(group.runs.count == 1 ? "" : "s")")
                .font(.callout).foregroundStyle(.secondary)
            Table(group.runs, selection: Binding(get: { runID ?? group.runs.first?.id }, set: { runID = $0 })) {
                TableColumn("Date") { row in
                    Text(row.record.date, format: .dateTime.month(.abbreviated).day().hour().minute())
                        .lineLimit(1).help(row.record.date.formatted(date: .complete, time: .standard))
                }.width(min: 95, ideal: 122, max: 155)
                TableColumn("Runtime") { row in
                    Text(row.record.engine.rawValue).lineLimit(1).help(row.record.engine.rawValue)
                }.width(min: 70, ideal: 95, max: 140)
                TableColumn("Passed") { row in
                    Text("\(row.summary.correct)/\(row.summary.attempted)").monospacedDigit()
                }.width(min: 48, ideal: 56, max: 75)
                TableColumn("Answer") { row in
                    Text(BenchmarksFormat.duration(row.summary.medianAnswerMS)).monospacedDigit()
                }.width(min: 65, ideal: 78, max: 110)
                TableColumn("First text") { row in
                    Text(BenchmarksFormat.duration(row.summary.medianFirstTextMS)).monospacedDigit()
                }.width(min: 65, ideal: 78, max: 110)
            }
            .frame(height: min(230, max(100, CGFloat(group.runs.count * 28 + 32))))
            .accessibilityLabel("Matched benchmark runs. Select a row for task outcomes and settings.")
            Text(group.suite == "Quick"
                 ? "Times are warm-run medians. Cold start is shown below. Passed counts exclude the cold request."
                 : "Answer is median workflow wall time, including local work. First-text timing is not measured for this suite.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var externalContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("External server reports").font(.system(size: 15, weight: .semibold))
            Text("A separate chat-template track, not local-launcher measurements. Model-ID hashes identify server labels, not model weights. Hardware and server settings were not pinned, so these reports are not matched comparisons or recommendation evidence.")
                .font(.callout).foregroundStyle(.secondary)
        }
        if let error = model.snapshot.externalError {
            errorView("Couldn’t read external reports", error: error)
        } else if model.snapshot.external.isEmpty && !model.loading {
            Label("No external reports saved", systemImage: "externaldrive")
                .font(.headline).padding(.top, 12)
            Text("Reports appear after an external benchmark is explicitly run from Terminal against an existing server. Refresh only reads saved reports; it never contacts or starts that server.")
                .font(.callout).foregroundStyle(.secondary)
        } else if !model.snapshot.external.isEmpty {
            Table(model.snapshot.external, selection: Binding(get: { externalID ?? model.snapshot.external.first?.id }, set: { externalID = $0 })) {
                TableColumn("Date") { row in
                    Text(Date(timeIntervalSince1970: row.record.timestamp), format: .dateTime.month(.abbreviated).day().hour().minute())
                        .lineLimit(1)
                }.width(min: 95, ideal: 120, max: 155)
                TableColumn("Runtime") { row in Text(row.record.engine.rawValue).lineLimit(1).help(row.record.engine.rawValue) }
                    .width(min: 65, ideal: 90, max: 130)
                TableColumn("Model-ID hash") { row in
                    Text(String(row.record.modelIDSHA256.prefix(10))).font(.system(.body, design: .monospaced))
                        .help(row.record.modelIDSHA256)
                }.width(min: 90, ideal: 110, max: 160)
                TableColumn("Passed") { row in Text("\(row.passed)/\(row.record.samples.count)").monospacedDigit() }
                    .width(min: 48, ideal: 56, max: 70)
                TableColumn("Answer") { row in Text(BenchmarksFormat.duration(row.medianMS)).monospacedDigit() }
                    .width(min: 65, ideal: 78, max: 110)
            }
            .frame(height: min(230, max(100, CGFloat(model.snapshot.external.count * 28 + 32))))
            .accessibilityLabel("External benchmark reports")
            if let external { BenchmarksExternalDetail(run: external) }
        }
    }

    private func errorView(_ title: String, error: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: "exclamationmark.triangle").font(.headline)
            Text(error).font(.callout).textSelection(.enabled)
            Text("The history was not changed. Correct the file or its permissions, then use Refresh.")
                .font(.callout).foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }
}

@MainActor
private struct BenchmarksRunDetail: View {
    let run: BenchmarksRun

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Divider()
            HStack(alignment: .firstTextBaseline) {
                Text("Selected measurement").font(.system(size: 15, weight: .semibold))
                Spacer()
                Text(run.record.date.formatted(date: .abbreviated, time: .shortened))
                    .font(.callout).foregroundStyle(.secondary)
            }
            Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 8) {
                metric("Runtime", "\(run.record.engine.rawValue) · \(run.record.serverVersion ?? "version not recorded")")
                metric("Strict passes", "\(run.summary.correct) of \(run.summary.attempted)")
                metric("Correct content", "\(run.summary.scores.correctContent) of \(run.summary.attempted) · \(run.summary.scores.unverified) unverified")
                metric("Valid format", "\(run.summary.scores.validFormat) of \(run.summary.attempted)")
                metric("Median answer", BenchmarksFormat.duration(run.summary.medianAnswerMS))
                metric("Median correct", BenchmarksFormat.duration(run.summary.medianCorrectMS))
                if run.record.quality == nil {
                    metric("Median first text", BenchmarksFormat.duration(run.summary.medianFirstTextMS))
                    metric("Cold first text", BenchmarksFormat.duration(run.summary.coldFirstTextMS))
                    metric("Cold answer", BenchmarksFormat.duration(run.summary.coldAnswerMS))
                    if let correct = run.summary.coldCorrect { metric("Cold task", correct ? "Passed" : "Failed") }
                    metric("Output / wall time", BenchmarksFormat.number(run.summary.outputTokensPerWallSecond) + " tokens/s")
                    metric("Server decode", BenchmarksFormat.number(run.summary.serverDecodeTokensPerSecond) + " tokens/s")
                }
                metric("Token-limited tasks", run.summary.limited.formatted())
                metric("Server ready", BenchmarksFormat.duration(run.record.readyMS))
                metric("Estimated memory", BenchmarksFormat.bytes(run.record.memory.estimatedBytes))
                if let bytes = run.record.reportedMemoryBytes { metric("Reported memory", BenchmarksFormat.bytes(bytes)) }
                if let bytes = run.record.sampledResidentBytes { metric("Server RSS sample", BenchmarksFormat.bytes(bytes)) }
            }
            .font(.callout)
            Text("Only strict passes count toward recommendations. Content can include a correct payload in the wrong format. Truncated answers are unverified. RSS samples exclude child processes.")
                .font(.caption).foregroundStyle(.secondary)
            Text("Task outcomes").font(.system(size: 15, weight: .semibold))
            BenchmarksTaskOutcomes(rows: taskRows)
                .id("\(run.id)-\(run.record.date.timeIntervalSince1970)-\(run.record.conditions.modelSHA256)")
            DisclosureGroup("Conditions & pinned identities") {
                VStack(alignment: .leading, spacing: 14) {
                    Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 8) {
                        metric("Suite", "\(BenchmarksFormat.suite(run.record.conditions.suite)) · version \(run.record.conditions.suite)")
                        metric("Context", run.record.conditions.context.formatted() + " tokens")
                        metric("Rounds", run.record.conditions.rounds.formatted())
                        metric("Machine", run.record.conditions.machine)
                        metric("Physical memory", BenchmarksFormat.bytes(run.record.conditions.physicalBytes))
                        metric("System", run.record.conditions.os)
                        metric("Variant", run.record.conditions.variant.rawValue)
                        metric("Model", "\(run.record.metadata.family) · \(run.record.metadata.quantization) · \(run.record.metadata.architecture.rawValue)")
                        metric("Memory policy", run.record.conditions.memoryMode?.rawValue ?? "Engine default (legacy)")
                        if let mib = run.record.conditions.expertCacheMiB { metric("Expert cache", "\(mib.formatted()) MiB") }
                        if let loops = run.record.conditions.loopOverride { metric("Loop override", loops.formatted()) }
                        else if let loops = run.record.metadata.loops { metric("Checkpoint loops", loops.formatted()) }
                        if let settings = run.record.conditions.settings {
                            metric("Output budget", "\(settings.maxTokens.formatted()) tokens")
                            metric("Thinking", settings.thinking.rawValue)
                            metric("Prefix policy", settings.prefix.rawValue)
                            if let policy = settings.enhancement {
                                metric("Qwen4 looping", policy.loop.title)
                                metric("Speculation", policy.speculation.title)
                                metric("KV cache", policy.kv.title)
                            }
                        } else {
                            metric("Generation", "Legacy settings not recorded; kept separate from current settings")
                        }
                    }
                    .font(.callout)
                    BenchmarksDigest(title: "Pinned model SHA-256", digest: run.record.conditions.modelSHA256)
                    if let digest = run.record.conditions.draftSHA256 { BenchmarksDigest(title: "Pinned draft SHA-256", digest: digest) }
                    if let digest = run.record.conditions.settings?.enhancement?.adapterSHA256 {
                        BenchmarksDigest(title: "Loop adapter SHA-256", digest: digest)
                    }
                    if let digest = run.record.executableSHA256 { BenchmarksDigest(title: "Runtime executable SHA-256", digest: digest) }
                    if !run.record.memory.assumptions.isEmpty {
                        Text(run.record.memory.assumptions.joined(separator: "\n"))
                            .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    Text("Only exact recorded conditions are grouped above. Runtime versions and executable digests may differ between runs; inspect them before attributing a speed change. A cache name is a display hint, not a new verification of model weights.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(.top, 12)
            }
            .font(.callout)
        }
    }

    private var taskRows: [BenchmarksTaskRow] {
        if let quality = run.record.quality {
            return quality.enumerated().map { index, result in
                let prompt = result.steps.reduce(0) { $0 + $1.promptTokens }
                let output = result.steps.reduce(0) { $0 + $1.completionTokens }
                let cached = result.steps.compactMap(\.cachedTokens)
                return BenchmarksTaskRow(id: index, task: result.task, round: "Round \(result.round)",
                                         passed: result.verdict.outcome == .passed,
                                         outcome: result.verdict.alternateCorrect == true ? "Correct content, invalid format" : BenchmarksFormat.outcome(result.verdict.outcome.rawValue),
                                         elapsedMS: result.wallMS, firstMS: nil,
                                         detail: "\(result.verdict.passed)/\(result.verdict.total) checks · \(result.steps.count) requests · \(prompt.formatted()) input / \(output.formatted()) output tokens"
                                            + (cached.isEmpty ? "" : " · \(cached.reduce(0, +).formatted()) cached tokens"))
            }
        }
        return run.record.samples.enumerated().map { index, sample in
            let outcome = sample.outcome.map { BenchmarksFormat.outcome($0.rawValue) }
                ?? (sample.correct ? "Passed" : (sample.finishReason == "length" ? "Token limit" : "Failed (legacy verdict)"))
            return BenchmarksTaskRow(id: index, task: sample.workload.rawValue,
                                     round: sample.round == 0 ? "Cold" : "Round \(sample.round)",
                                     passed: sample.correct, outcome: outcome,
                                     elapsedMS: sample.elapsedMS, firstMS: sample.firstTokenMS,
                                     detail: "\(sample.promptTokens.map { $0.formatted() } ?? "—") input / \(sample.generatedTokens.map { $0.formatted() } ?? "—") output tokens"
                                        + (sample.cachedPromptTokens.map { " · \($0.formatted()) cached" } ?? "")
                                        + (sample.fencedPayloadCorrect == true ? " · Correct content, invalid fenced format" : ""))
        }
    }

    private func metric(_ title: String, _ value: String) -> some View {
        GridRow(alignment: .firstTextBaseline) {
            Text(title).foregroundStyle(.secondary).gridColumnAlignment(.leading)
            Text(value).monospacedDigit().textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct BenchmarksTaskRow: Identifiable {
    let id: Int
    let task: String
    let round: String
    let passed: Bool
    let outcome: String
    let elapsedMS: Double
    let firstMS: Double?
    let detail: String
}

@MainActor
private struct BenchmarksTaskOutcomes: View {
    let rows: [BenchmarksTaskRow]

    private var tasks: [String] {
        var seen = Set<String>()
        return rows.compactMap { seen.insert($0.task).inserted ? $0.task : nil }
    }

    var body: some View {
        VStack(spacing: 0) {
            ForEach(tasks, id: \.self) { task in
                let results = rows.filter { $0.task == task }
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(results) { result in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(alignment: .firstTextBaseline, spacing: 10) {
                                    Text(result.round).foregroundStyle(.secondary).frame(width: 65, alignment: .leading)
                                    Label(result.outcome, systemImage: result.passed ? "checkmark.circle" : "exclamationmark.circle")
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    Text(BenchmarksFormat.duration(result.elapsedMS)).monospacedDigit()
                                }
                                if let first = result.firstMS {
                                    Text("First text \(BenchmarksFormat.duration(first))")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Text(result.detail).font(.caption).foregroundStyle(.secondary)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                    .padding(.vertical, 10)
                } label: {
                    HStack {
                        Text(BenchmarksFormat.task(task)).lineLimit(1).help(BenchmarksFormat.task(task))
                        Spacer(minLength: 8)
                        Text("\(results.filter(\.passed).count)/\(results.count)")
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 9)
                if task != tasks.last { Divider() }
            }
        }
        .font(.callout)
    }
}

@MainActor
private struct BenchmarksDigest: View {
    let title: String
    let digest: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button { BenchmarksFormat.copy(digest) } label: { Image(systemName: "doc.on.doc") }
                    .buttonStyle(.borderless)
                    .help("Copy \(title.lowercased())")
                    .accessibilityLabel("Copy \(title.lowercased())")
            }
            Text(digest).font(.system(.caption, design: .monospaced))
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
}

@MainActor
private struct BenchmarksExternalDetail: View {
    let run: BenchmarksExternalRun

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Divider()
            Text("Selected external report").font(.system(size: 15, weight: .semibold))
            Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 8) {
                metric("Recorded", Date(timeIntervalSince1970: run.record.timestamp).formatted(date: .abbreviated, time: .standard))
                metric("Runtime", "\(run.record.engine.rawValue) · \(run.record.serverVersion ?? "version not recorded")")
                metric("Protocol", "Chat template v\(run.record.chatTemplateVersion) · quick suite v\(run.record.suiteVersion)")
                metric("Rounds", run.record.rounds.formatted())
                metric("Settings", "Temperature 0 · 512 output tokens · nonstreaming")
                metric("Qualification", BenchmarksFormat.duration(run.record.qualificationMS))
                metric("Median answer", BenchmarksFormat.duration(run.medianMS))
                metric("Tasks passed", "\(run.passed) of \(run.record.samples.count)")
            }
            .font(.callout)
            BenchmarksDigest(title: "Server model-ID SHA-256 (not weights)", digest: run.record.modelIDSHA256)
            Text("Task outcomes").font(.system(size: 15, weight: .semibold))
            BenchmarksTaskOutcomes(rows: run.record.samples.enumerated().map { index, sample in
                BenchmarksTaskRow(id: index, task: sample.workload.rawValue, round: "Round \(sample.round)",
                                  passed: sample.verdict == .passed,
                                  outcome: BenchmarksFormat.outcome(sample.verdict.rawValue),
                                  elapsedMS: sample.elapsedMS, firstMS: nil,
                                  detail: "\(sample.promptTokens.map { $0.formatted() } ?? "—") input / \(sample.generatedTokens.map { $0.formatted() } ?? "—") output tokens")
            })
            .id(run.id)
        }
    }

    private func metric(_ title: String, _ value: String) -> some View {
        GridRow(alignment: .firstTextBaseline) {
            Text(title).foregroundStyle(.secondary)
            Text(value).monospacedDigit().textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

import SwiftUI

/// Inspect the running service's resident, never the uncommitted choices in the launcher.
private struct AgentHealth: Decodable, Equatable {
    let preset: String
    let loaded, busy: Bool
    let syncFailed: Bool?
    let modelName, engine, engineVersion, optimization, evidence, quantization: String?
    let context, maxTokens, loops, expertCacheMiB: Int?
    let thinking, kvFormat, memoryMode, speculation, qwenLoop: String?
    let residentBytes, memoryBytes: UInt64?
    let tokensPerSecond: Double?

    static func read() async throws -> Self {
        let request = URLRequest(url: URL(string: "http://127.0.0.1:11481/health")!, timeoutInterval: 3)
        let response = try await RuntimeURLSessionTransport().send(request, maximumResponseBytes: 32_768)
        let state = try JSONDecoder().decode(Self.self, from: response.data)
        guard response.response.statusCode == 200, state.preset == "agents" else { throw RuntimeError("Not an agent service.") }
        return state
    }
}

@MainActor struct AgentInference: View {
    @State private var state: AgentHealth?
    @State private var unavailable = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let state {
                HStack {
                    Circle().fill(state.busy ? Color.accentColor : .green).frame(width: 8, height: 8)
                    Text(state.busy ? (state.loaded ? "Processing" : "Loading") : (state.loaded ? "Loaded" : "Ready"))
                        .fontWeight(.semibold)
                    Spacer()
                    Text("OMP & Pi  ·  127.0.0.1:11481").foregroundStyle(.secondary)
                }
                if state.syncFailed == true {
                    Label("Model sync failed. Check the managed providers before changing presets.", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                if state.loaded {
                    resident(state)
                } else {
                    ContentUnavailableView(state.busy ? "Preparing the model" : "No model loaded", systemImage: "cpu",
                        description: Text(state.busy ? "Waiting for the local engine to start." : "Send a prompt in OMP or Pi to load a model. Idle weights are released after five minutes."))
                }
            } else if unavailable {
                ContentUnavailableView("Service unavailable", systemImage: "network.slash", description: Text("Check the local-ai login service. Reconnecting…"))
            } else {
                ProgressView("Checking the agent service…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .font(.callout).padding(.horizontal, 20).padding(.vertical, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task {
            while !Task.isCancelled {
                let update = try? await AgentHealth.read()
                if update != state { state = update }
                unavailable = update == nil
                do { try await Task.sleep(for: .seconds(1)) } catch { break }
            }
        }
    }

    private func metric(_ title: String, _ reading: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).foregroundStyle(.secondary)
            Text(reading).font(.title3.weight(.medium)).monospacedDigit()
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func resident(_ s: AgentHealth) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(s.modelName ?? "Local model").font(.headline).textSelection(.enabled)
                GroupBox {
                    HStack {
                        metric("Server RSS", s.residentBytes.map { String(format: "%.2f GiB", Double($0) / 1_073_741_824) } ?? "—")
                        metric("Latest output", s.tokensPerSecond.map { String(format: "%.1f tok/s", $0) } ?? "—")
                        metric("Context", s.context?.formatted() ?? "—")
                    }.padding(8)
                }
                Grid(alignment: .leading, horizontalSpacing: 28, verticalSpacing: 9) {
                    detail("Engine", [s.engine, s.engineVersion].compactMap { $0 }.joined(separator: " · "))
                    detail("Preset", s.optimization)
                    detail("Quantization", s.quantization)
                    detail("Reasoning", s.thinking?.capitalized)
                    detail("Reply limit", s.maxTokens.map { "\($0.formatted()) tokens" })
                    detail("KV cache", s.kvFormat == "auto" ? "Engine default" : s.kvFormat?.uppercased())
                    detail("Speculation", s.speculation.flatMap(ModelEnhancement.Speculation.init(rawValue:))?.title)
                    detail("Loops", s.loops.map { "\($0)×" } ?? s.qwenLoop.flatMap(ModelEnhancement.Loop.init(rawValue:))?.title ?? "Off")
                    detail("Memory", (s.memoryMode?.capitalized ?? "—") + (s.expertCacheMiB.map { " · \($0) MiB expert cache" } ?? ""))
                    if let bytes = s.memoryBytes { detail("Engine reported", String(format: "%.2f GiB", Double(bytes) / 1_073_741_824)) }
                }
                Divider()
                if let evidence = s.evidence { Text(evidence) }
                Text("RSS is the server’s resident memory. Speed uses the latest reported token count; a dash means no sample is available.")
                    .foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 2)
        }
    }

    private func detail(_ name: String, _ value: String?) -> some View {
        GridRow { Text(name).foregroundStyle(.secondary); Text(value ?? "—").textSelection(.enabled) }
    }
}

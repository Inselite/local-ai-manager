import SwiftUI

@MainActor struct AgentTuningControls: View {
    let model: AgentModel
    @Binding var settings: AgentTuning

    var body: some View {
        HStack {
            Picker("Engine", selection: Binding(get: { settings.engine }, set: { engine in
                let context = settings.context, thinking = settings.thinking
                settings = model.defaults(for: engine)
                settings.context = context
                settings.thinking = thinking
            })) {
                ForEach(model.engines, id: \.self) { Text(RuntimeCatalog.descriptor($0).name).tag($0) }
            }.disabled(model.engines.count == 1)
            Picker("Context", selection: $settings.context) {
                ForEach([4096, 8192, 16384, 24576].filter { $0 < model.maximumContext } + [model.maximumContext], id: \.self) {
                    Text($0.formatted()).tag($0)
                }
            }
        }
        if model.metadata.family == "dory2" {
            Picker("Dory loops", selection: $settings.doryLoops) {
                Text("Default").tag(Int?.none)
                ForEach(1...4, id: \.self) { Text("\($0)×").tag(Optional($0)) }
            }.pickerStyle(.segmented)
        }
        if model.metadata.isQwen4GGUF {
            if settings.engine == .splash {
                HStack {
                    Picker("Memory", selection: $settings.memory) {
                        Text("Standard").tag(BenchmarkMemoryMode.standard)
                        Text("Stream experts").tag(BenchmarkMemoryMode.streamed)
                        Text("Resident").tag(BenchmarkMemoryMode.resident)
                    }
                    if settings.memory == .streamed {
                        Picker("Cache", selection: $settings.expertMiB) {
                            ForEach(expertSizes, id: \.self) { Text("\($0) MiB").tag($0) }
                        }
                    }
                }
                HStack {
                    Picker("Qwen loops", selection: $settings.loop) {
                        ForEach(model.installedLoops, id: \.self) { Text($0.title).tag($0) }
                    }.help("Install additional loop adapters in Enhancements.")
                    Text("DFlash2").foregroundStyle(.secondary)
                }
            } else {
                HStack {
                    Picker("Memory", selection: $settings.memory) {
                        Text("Standard").tag(BenchmarkMemoryMode.standard)
                        if (model.metadata.embeddingTableBytes ?? 0) > 1 << 30 {
                            Text("Lazy mapped").tag(BenchmarkMemoryMode.mapped)
                        }
                    }
                    Picker("Speculation", selection: $settings.speculation) {
                        Text("Off").tag(ModelEnhancement.Speculation.off)
                        if model.metadata.hasNextTokenHead == true { Text("MTP").tag(ModelEnhancement.Speculation.mtp) }
                    }
                }
            }
            Picker("KV cache", selection: $settings.kv) {
                ForEach(kvFormats, id: \.self) { Text($0.title).tag($0) }
            }.pickerStyle(.segmented)
        }
    }

    private var kvFormats: [ModelEnhancement.KV] {
        settings.engine == .splash ? [.auto, .bf16, .int8, .nvfp4] : [.auto, .bf16]
    }

    private var expertSizes: [Int] {
        let sizes = [4096, 6144, 8192, 12288, 16384].filter { (UInt64($0) << 20) < (model.metadata.routedExpertBytes ?? 0) }
        return sizes.contains(settings.expertMiB) ? sizes : (sizes + [settings.expertMiB]).sorted()
    }
}

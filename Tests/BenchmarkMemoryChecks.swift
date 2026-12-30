import Darwin
import Foundation

/// No dependence on the test machine's load or installed engines.
enum BenchmarkMemoryChecks {
    static func run() throws {
        let gib: UInt64 = 1 << 30
        var vm = vm_statistics64()
        vm.free_count = 10
        vm.speculative_count = 4
        vm.external_page_count = 20
        vm.purgeable_count = 5
        vm.internal_page_count = 30
        vm.inactive_count = 40
        vm.compressor_page_count = 16
        vm.wire_count = 10
        let pages = BenchmarkResources.Pages(vm, pageSize: 16_384)
        precondition(pages.available(physical: gib) == 31 * 16_384)
        precondition(pages.available(physical: 40 * 16_384) == 14 * 16_384)
        let old = Data(#"{"physicalBytes":65536,"reclaimableEstimate":0,"swapBytes":0,"pressure":1,"thermal":0}"#.utf8)
        let legacy = try JSONDecoder().decode(BenchmarkResources.self, from: old)
        precondition(legacy.pages == nil && legacy.budgetBytes == 0)

        func mac(_ budget: UInt64, pressure: Int32 = 1, thermal: Int = 0) -> BenchmarkResources {
            BenchmarkResources(physicalBytes: 64 * gib, reclaimableEstimate: budget + 4 * gib, swapBytes: 6 * gib,
                               pressure: pressure, thermal: thermal)
        }
        let model = BenchmarkMetadata(family: "qwen4exp", architecture: .hybridMoE, variant: .uncensored, quantization: "Q4_K_M",
                                      weightBytes: 36 * gib, experts: 256, activeExperts: 8, layers: 64, kvHeads: 8, headDimension: 128,
                                      embeddingTableBytes: 11 * gib, routedExpertBytes: 20 * gib)
        let exact = try BenchmarkInspector.memory(model, engine: .ollama, context: 4096).estimatedBytes
        let fits = try BenchmarkMemoryPlan(model, engine: .ollama, context: 4096, system: mac(exact))
        precondition(fits.advice.decision == .fits && fits.advice.suggestedContext == 4096)
        let tight = try BenchmarkMemoryPlan(model, engine: .ollama, context: 8192, system: mac(exact))
        precondition(tight.advice.decision == .reduceContext && tight.advice.suggestedContext == 4096)
        try denied { _ = try tight.admit(.standard) } // never silently truncate
        let missing = try BenchmarkMemoryPlan(model, engine: .ollama, context: 2048, system: mac(31 * gib))
        precondition(missing.advice.decision == .closeApps && missing.advice.choices.count == 1)
        try denied { _ = try missing.admit(.mapped) }
        let limited = BenchmarkResources(physicalBytes: 24 * gib, reclaimableEstimate: 20 * gib, swapBytes: 0, pressure: 1, thermal: 0)
        let tooLarge = try BenchmarkMemoryPlan(model, engine: .llamaCPP, context: 2048, system: limited)
        precondition(tooLarge.advice.decision == .insufficientMemory)
        let tiny = try BenchmarkMemoryPlan(model, engine: .ollama, context: 1024, system: mac(55 * gib))
        precondition(tiny.advice.decision == .contextTooSmall)
        try denied { _ = try tiny.admit(.standard) }
        let paused = try BenchmarkMemoryPlan(model, engine: .llamaCPP, context: 2048, system: mac(55 * gib, pressure: 2))
        precondition(paused.advice.decision == .waitForSystem && paused.advice.suggestedMode == nil)
        try denied { _ = try paused.admit(.mapped) }
        try denied { try mac(55 * gib, thermal: ProcessInfo.ThermalState.serious.rawValue).check() }

        let mapped = try BenchmarkMemoryPlan(model, engine: .llamaCPP, context: 2048, system: mac(31 * gib))
        precondition(mapped.advice.decision == .mappedWeights && mapped.advice.suggestedMode == .mapped)
        try denied { _ = try mapped.admit(.standard) }
        let lazy = try mapped.admit(.mapped)
        precondition(lazy.memory.estimatedBytes == mapped.standard.estimatedBytes - 10 * gib)
        precondition(lazy.arguments == ["--load-mode", "mmap", "--lazy-mode", "on"])
        var unknown = model
        unknown.embeddingTableBytes = nil
        unknown.routedExpertBytes = nil
        let noEvidence = try BenchmarkMemoryPlan(unknown, engine: .llamaCPP, context: 2048, system: mac(31 * gib))
        precondition(noEvidence.advice.decision == .closeApps)
        try denied { _ = try noEvidence.admit(.mapped) }
        let noDraft = try BenchmarkMemoryPlan(model, engine: .splash, context: 2048, system: mac(16 * gib))
        precondition(noDraft.advice.decision == .draftRequired)
        try denied { _ = try noDraft.admit(.streamed) }
        let splash = try BenchmarkMemoryPlan(model, engine: .splash, context: 2048, system: mac(16 * gib), draftBytes: gib)
        precondition(splash.advice.decision == .streamExperts)
        let stream = try splash.admit(.streamed)
        precondition(stream.memory.estimatedBytes == 16 * gib)
        precondition(stream.arguments == ["--expert-memory", String(4 * gib), "--ple-memory", String(gib / 4),
                                          "--ple-file-cache", "off", "--max-memory", String(16 * gib)])
        try denied { _ = try splash.admit(.resident) }
        let roomy = try BenchmarkMemoryPlan(model, engine: .splash, context: 2048, system: mac(33 * gib), draftBytes: gib)
        let resident = try roomy.admit(.resident)
        precondition(resident.memory.estimatedBytes == 32 * gib && resident.arguments == ["--expert-memory", "off",
                     "--ple-memory", String(gib / 4), "--ple-file-cache", "off", "--max-memory", String(32 * gib)])
        let small = try BenchmarkMemoryPlan(model, engine: .splash, context: 2048, system: mac(14 * gib), draftBytes: gib, expertMiB: 2048)
        let reduced = try small.admit(.streamed)
        precondition(reduced.memory.estimatedBytes == 14 * gib && reduced.arguments[1] == String(2 * gib))
        try denied { _ = try BenchmarkMemoryPlan(model, engine: .splash, context: 2048, system: mac(16 * gib), expertMiB: -1) }
        let shifted = try BenchmarkMemoryPlan(model, engine: .splash, context: 2048, system: mac(16 * gib - 1), draftBytes: gib)
        precondition(shifted.advice.decision == .closeApps && shifted.advice.choices.last?.shortfallBytes == 1)
        try denied { _ = try shifted.admit(.streamed) }
        try denied { _ = try BenchmarkMemoryPlan(model, engine: .splash, context: 2048, system: mac(gib), draftBytes: .max) }
        print("PASS: VM accounting, reserve boundaries, smaller context, explicit lazy and streamed memory plans, pressure and draft gates")
    }

    private static func denied(_ operation: () throws -> Void) throws {
        do { try operation() } catch is RuntimeError { return }
        throw RuntimeError("An unsafe memory configuration was admitted.")
    }
}

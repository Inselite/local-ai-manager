import Foundation

/// No network or real app state: deliberately damaged adapters exercise fail-closed paths.
enum LoopAdapterChecks {
    static func run(home: String) async throws {
        let fm = FileManager.default
        let scratch = URL(fileURLWithPath: home).appendingPathComponent("loop-adapter-checks-" + UUID().uuidString)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: scratch) }
        let root = scratch.appendingPathComponent("managed")
        let store = LoopAdapterStore(root: root)
        let manifestName = "loop_adapter_mlx.json"
        let weightsName = "loop_adapter_mlx.safetensors"
        let sentinel = Data("Unrelated user data must survive.".utf8)
        let base = scratch.appendingPathComponent("base-model.safetensors")
        try sentinel.write(to: base)

        let twoPassDigest = try LoopAdapterStore.digest(2)
        let threePassDigest = try LoopAdapterStore.digest(3)
        precondition(twoPassDigest == "29ad0883ac13cae577831a80fd68779f416fac9efb453212aef7c17526b42833")
        precondition(threePassDigest == "48a982575a45f3da3a5afb3845418cf8ba154d68e696b377ee6262486d498d66")
        precondition(!store.installed(2) && !store.installed(3))
        try rejected { _ = try store.verify(2) }
        try store.remove(2)
        for passes in [-1, 0, 1, 4, Int.max] {
            precondition(!store.installed(passes))
            try rejected { _ = try LoopAdapterStore.digest(passes) }
            try rejected { _ = try store.verify(passes) }
            try rejected { try store.remove(passes) }
            try rejected { _ = try store.snapshot(passes, to: scratch.appendingPathComponent("invalid")) }
            try await rejectedAsync { try await store.install(passes) }
        }
        precondition(!fm.fileExists(atPath: root.path))

        for passes in [2, 3] {
            let folder = root.appendingPathComponent("default_t\(passes)")
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let manifest = folder.appendingPathComponent(manifestName)
            let weights = folder.appendingPathComponent(weightsName)
            try manifestFixture(passes).write(to: manifest)
            // Sparse wrong bytes, exact pinned size: a cheap presence check must
            // never be mistaken for permission to load or snapshot this adapter.
            _ = fm.createFile(atPath: weights.path, contents: nil)
            let handle = try FileHandle(forWritingTo: weights)
            try handle.truncate(atOffset: passes == 2 ? 23_891_136 : 24_515_568)
            try handle.close()
            precondition(store.installed(passes))
            try rejected { _ = try store.verify(passes) }
            // Existing corrupt installations fail before any attempted download.
            try await rejectedAsync { try await store.install(passes) }
            let failed = scratch.appendingPathComponent("failed-snapshot-\(passes)")
            try rejected { _ = try store.snapshot(passes, to: failed) }
            precondition(!fm.fileExists(atPath: failed.path))
            let leftovers = try fm.contentsOfDirectory(atPath: scratch.path)
            precondition(!leftovers.contains { $0.hasPrefix(".loop-snapshot-") || $0.hasPrefix(".install-") })

            // A same-size manifest edit must also fail the byte-level pin.
            var changed = manifestFixture(passes)
            changed[changed.startIndex] = 0x20
            try changed.write(to: manifest)
            precondition(store.installed(passes))
            try rejected { _ = try store.verify(passes) }
            try Data("truncated".utf8).write(to: weights)
            precondition(!store.installed(passes))
            try store.remove(passes)
            precondition(!fm.fileExists(atPath: folder.path))
        }

        let folder = root.appendingPathComponent("default_t2")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let manifest = folder.appendingPathComponent(manifestName)
        let weights = folder.appendingPathComponent(weightsName)
        try Data("broken manifest".utf8).write(to: manifest)
        try Data("broken weights".utf8).write(to: weights)
        let unrelated = folder.appendingPathComponent("personal-notes.txt")
        try sentinel.write(to: unrelated)
        try rejected { try store.remove(2) }
        precondition(fm.fileExists(atPath: manifest.path) && fm.fileExists(atPath: weights.path))
        let untouched = try Data(contentsOf: unrelated)
        precondition(untouched == sentinel)
        try fm.removeItem(at: unrelated)

        let existing = scratch.appendingPathComponent("existing-snapshot")
        try fm.createDirectory(at: existing, withIntermediateDirectories: false)
        try sentinel.write(to: existing.appendingPathComponent("keep"))
        try rejected { _ = try store.snapshot(2, to: existing) }
        let kept = try Data(contentsOf: existing.appendingPathComponent("keep"))
        precondition(kept == sentinel)
        let dangling = scratch.appendingPathComponent("dangling-snapshot")
        let absent = scratch.appendingPathComponent("must-stay-absent")
        try fm.createSymbolicLink(at: dangling, withDestinationURL: absent)
        try rejected { _ = try store.snapshot(2, to: dangling) }
        let linkTarget = try fm.destinationOfSymbolicLink(atPath: dangling.path)
        precondition(linkTarget == absent.path && !fm.fileExists(atPath: absent.path))

        // Damaged file links are safe to unlink, never safe to follow or hash.
        try fm.removeItem(at: manifest)
        try fm.createSymbolicLink(at: manifest, withDestinationURL: base)
        precondition(!store.installed(2))
        try rejected { _ = try store.verify(2) }
        try rejected { _ = try store.snapshot(2, to: scratch.appendingPathComponent("linked-file-snapshot")) }
        try store.remove(2)
        let survivingBase = try Data(contentsOf: base)
        precondition(survivingBase == sentinel && !fm.fileExists(atPath: folder.path))

        // A directory using a managed filename is not a damaged managed file.
        try fm.createDirectory(at: manifest, withIntermediateDirectories: true)
        try sentinel.write(to: manifest.appendingPathComponent("keep"))
        try rejected { try store.remove(2) }
        let nested = try Data(contentsOf: manifest.appendingPathComponent("keep"))
        precondition(nested == sentinel)
        try fm.removeItem(at: folder)

        let outside = scratch.appendingPathComponent("outside")
        try fm.createDirectory(at: outside, withIntermediateDirectories: false)
        try sentinel.write(to: outside.appendingPathComponent(manifestName))
        try fm.createSymbolicLink(at: folder, withDestinationURL: outside)
        precondition(!store.installed(2))
        try rejected { _ = try store.verify(2) }
        try rejected { try store.remove(2) }
        try await rejectedAsync { try await store.install(2) }
        try fm.removeItem(at: folder)

        let redirected = scratch.appendingPathComponent("redirected")
        try fm.createSymbolicLink(at: redirected, withDestinationURL: outside)
        let redirectedStore = LoopAdapterStore(root: redirected)
        precondition(!redirectedStore.installed(2))
        try rejected { _ = try redirectedStore.verify(2) }
        try rejected { try redirectedStore.remove(2) }
        try await rejectedAsync { try await redirectedStore.install(2) }
        let redirectedChild = LoopAdapterStore(root: redirected.appendingPathComponent("child"))
        try await rejectedAsync { try await redirectedChild.install(3) }
        precondition(!fm.fileExists(atPath: outside.appendingPathComponent("child").path))
        let outsideBytes = try Data(contentsOf: outside.appendingPathComponent(manifestName))
        precondition(outsideBytes == sentinel)
    }

    private static func rejected(_ operation: () throws -> Void) throws {
        do { try operation() } catch { return }
        preconditionFailure("An unsafe or corrupt loop adapter operation was accepted.")
    }

    private static func rejectedAsync(_ operation: () async throws -> Void) async throws {
        do { try await operation() } catch { return }
        preconditionFailure("An invalid loop adapter installation was accepted.")
    }

    private static func manifestFixture(_ passes: Int) -> Data {
        // Exact upstream JSON bytes at revision 1574631bdf25566d969a65292cc41234da4228c8.
        let sha = passes == 2 ? "29ad0883ac13cae577831a80fd68779f416fac9efb453212aef7c17526b42833"
                              : "48a982575a45f3da3a5afb3845418cf8ba154d68e696b377ee6262486d498d66"
        return Data(("""
        {
          "format": "mlx_serve_looped_qwen4_exp_v1",
          "source_ckpt": "ckpt_best.safetensors",
          "source_schema": "looped_qwen4_exp_v1",
          "sha256": "\(sha)",
          "num_passes": \(passes),
          "core_start": 12,
          "core_end": 28,
          "hc_count": 4,
          "hidden_size": 2048,
          "mixer_layers": [
            15,
            19,
            23,
            27
          ],
          "mixer_source": "core_exit",
          "s_hat_mode": "rms_match",
          "delta_rms_match": true,
          "sushi_compat": false,
          "strip_zero_loras": true,
          "max_trained_passes": 3,
          "coda_lora_layers": 0,
          "gate_lora_rank": 0,
          "coda_gate_lora_rank": 0,
          "loop_cd_omega": 0.0,
          "loop_cd_ref": "first",
          "loop_cd_rms_mode": "per_stream",
          "loop_cd_rms_match": true,
          "has_dflash_bridges": false,
          "dtype": "bfloat16",
          "tensor_count": \(passes == 2 ? 35 : 54)
        }
        """ + "\n").utf8)
    }
}

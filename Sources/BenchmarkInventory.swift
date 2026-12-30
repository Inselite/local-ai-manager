import Foundation

/// Passive discovery only. Cache labels are for display; they never join a run to a file.
struct BenchmarkInventory {
    struct Model {
        let selection: BenchmarkModel
        let metadata: BenchmarkMetadata
        var label: String { selection.label }
        var directory: Bool { selection.directory }
    }

    struct Draft {
        let selection: BenchmarkModel
        var label: String { selection.label }
        let bytes: UInt64
    }

    struct Runtime {
        let version: String?
        var executableSHA256: String?

        func matches(_ record: BenchmarkRecord) -> Bool {
            if let hash = record.executableSHA256 { return hash == executableSHA256 }
            guard let version, !version.isEmpty else { return false }
            return version == record.serverVersion
        }
    }

    enum Slot: Hashable {
        case standard(RuntimeID), dory

        init(_ record: BenchmarkRecord) {
            self = record.engine == .llamaCPP && record.metadata.family == "dory2" ? .dory : .standard(record.engine)
        }
    }

    var models: [String: [Model]] = [:]
    var drafts: [String: Draft] = [:]
    var runtimes: [Slot: Runtime] = [:]
    var detected: Set<RuntimeID> = []

    static func discover(_ records: [BenchmarkRecord]) async throws -> Self {
        var inventory = Self()
        let installations = BenchmarkServer.installations()
        inventory.detected = Set(installations.map(\.engine))
        for (slot, runs) in Dictionary(grouping: records, by: Slot.init) {
            try Task.checkCancellation()
            guard let record = runs.first else { continue }
            let engine = record.engine
            guard let launcher = try? await BenchmarkServer.resolve(engine, family: record.metadata.family, installations: installations) else { continue }
            var runtime = Runtime(version: launcher.version)
            if launcher.llamaBuild != nil || runs.contains(where: { $0.executableSHA256 != nil }) {
                do { runtime.executableSHA256 = try launcher.fingerprint(engine) }
                catch is CancellationError { throw CancellationError() }
                catch { continue }
            }
            inventory.runtimes[slot] = runtime
        }
        try inventory.resolveCache(records, ollama: LibraryScanner.ollamaModelsDir, hub: AppDelegate.hfHubDir)
        try Task.checkCancellation()
        return inventory
    }

    mutating func resolveCache(_ records: [BenchmarkRecord], ollama: String, hub: String) throws {
        guard !records.isEmpty else { return }
        let modelsBySHA = Dictionary(grouping: records, by: { $0.conditions.modelSHA256 })
        let draftsBySHA = Set(records.compactMap { $0.conditions.draftSHA256 })
        let needsDirectories = !draftsBySHA.isEmpty || records.contains { [.mlx, .rapidMLX].contains($0.engine) }
        let fm = FileManager.default
        func children(_ directory: URL) -> [URL] {
            let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
            return (files ?? []).sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
        func addModel(_ selection: BenchmarkModel, digest: String) {
            guard let runs = modelsBySHA[digest], let metadata = try? BenchmarkInspector.inspect(url: selection.source, displayName: selection.label),
                  runs.contains(where: { $0.metadata.weightBytes == metadata.weightBytes && $0.conditions.variant == metadata.variant }) else { return }
            models[digest, default: []].append(Model(selection: selection, metadata: metadata))
        }
        func addGGUF(_ selection: BenchmarkModel) {
            guard !selection.directory, let digest = selection.expectedSHA, let runs = modelsBySHA[digest],
                  let info = try? selection.source.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                  let size = info.fileSize, size > 0, let modified = info.contentModificationDate,
                  runs.contains(where: { $0.metadata.weightBytes == UInt64(size) && $0.date >= modified }) else { return }
            if size <= 1 << 20, (try? BenchmarkModel.fileDigest(selection.source)) != digest { return }
            addModel(selection, digest: digest)
        }
        for candidate in BenchmarkModel.candidates(root: ollama) {
            try Task.checkCancellation()
            if let model = try? BenchmarkModel.select(candidate.tag, root: ollama), let digest = model.expectedSHA,
               model.source.lastPathComponent == "sha256-" + digest { addGGUF(model) }
        }
        let base = URL(fileURLWithPath: hub).resolvingSymlinksInPath()
        for repo in children(base) where LibraryScanner.repoID(fromDir: repo.path) != nil {
            try Task.checkCancellation()
            // Directory enumeration can return /private/var while URL resolution returns /var.
            // Normalize that spelling on both sides without following a redirected repo or revision.
            guard repo.resolvingSymlinksInPath().path == (repo.path as NSString).standardizingPath else { continue }
            let blobs = (repo.appendingPathComponent("blobs").path as NSString).standardizingPath
            for snapshot in children(repo.appendingPathComponent("snapshots")) {
                guard snapshot.resolvingSymlinksInPath().path == (snapshot.path as NSString).standardizingPath else { continue }
                let files = children(snapshot)
                for file in files where file.pathExtension.lowercased() == "gguf" {
                    try Task.checkCancellation()
                    guard let model = try? BenchmarkModel.select(file.path), model.source.deletingLastPathComponent().path == blobs else { continue }
                    addGGUF(model)
                }
                guard needsDirectories, files.contains(where: { $0.pathExtension == "safetensors" }),
                      files.contains(where: { $0.lastPathComponent == "config.json" }),
                      let model = try? BenchmarkModel.select(snapshot.path), model.directory,
                      let identity = try? Self.cachedDirectory(model, blobs: blobs) else { continue }
                let digest = identity.digest
                if draftsBySHA.contains(digest), drafts[digest] == nil,
                   records.contains(where: { $0.conditions.draftSHA256 == digest && $0.date >= identity.modified }),
                   let bytes = try? BenchmarkCommand.draftSize(snapshot) {
                    drafts[digest] = Draft(selection: model, bytes: bytes)
                }
                if modelsBySHA[digest]?.contains(where: { $0.date >= identity.modified }) == true {
                    addModel(model, digest: digest)
                }
            }
        }
    }

    /// A snapshot digest covers *all* inputs including tokenizer and template. Git blob IDs
    /// are not SHA-256: hash small files locally. Large weights require an unchanged LFS address.
    private static func cachedDirectory(_ model: BenchmarkModel, blobs: String) throws -> (digest: String, modified: Date) {
        var modified = Date.distantPast
        var remaining = 32 << 20
        let digest = try model.directoryDigest { file in
            let blob = file.resolvingSymlinksInPath()
            let info = try blob.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
            guard blob.deletingLastPathComponent().path == blobs, info.isRegularFile == true,
                  let size = info.fileSize, let date = info.contentModificationDate else { throw RuntimeError("Missing cache blob.") }
            let name = blob.lastPathComponent
            if size > 1 << 20, name.utf8.count == 64, name.allSatisfy({ $0.isASCII && $0.isHexDigit }) {
                modified = max(modified, date)
                return name.lowercased()
            }
            guard size <= remaining else { throw RuntimeError("Unverified large snapshot file.") }
            remaining -= size
            return try BenchmarkModel.fileDigest(blob)
        }
        return (digest, modified)
    }
}

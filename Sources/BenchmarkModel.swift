import Foundation
import CryptoKit
import Darwin

/// A tag is a selection, never an artifact identity. Only the private snapshot is served.
struct BenchmarkModel {
    let source: URL
    let label: String
    let expectedSHA: String?
    let directory: Bool

    static func select(_ value: String, root: String = LibraryScanner.ollamaModelsDir) throws -> BenchmarkModel {
        let path = AppPaths.expand(value)
        if path.hasPrefix("/") {
            let url = URL(fileURLWithPath: path)
            let resolved = url.resolvingSymlinksInPath()
            let values = try resolved.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
            let directory = values.isDirectory == true
            guard directory || (values.isRegularFile == true && url.pathExtension.lowercased() == "gguf") else {
                throw RuntimeError("Choose a local GGUF file or MLX snapshot directory.")
            }
            let snapshot = directory ? url : url.deletingLastPathComponent()
            let repo = LibraryScanner.repoID(fromDir: snapshot.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent)
            let name = repo.map { directory ? $0 : $0 + "/" + url.lastPathComponent } ?? url.lastPathComponent
            // HF LFS snapshots point at content-addressed blobs. Verify these with
            // the same streaming digest as Ollama before any engine sees the file.
            let blob = resolved.lastPathComponent
            let contentAddressed = !directory && repo != nil && snapshot.deletingLastPathComponent().lastPathComponent == "snapshots"
                && resolved.deletingLastPathComponent().lastPathComponent == "blobs"
                && blob.utf8.count == 64 && blob.allSatisfy { $0.isASCII && $0.isHexDigit }
            return BenchmarkModel(source: resolved, label: name, expectedSHA: contentAddressed ? blob.lowercased() : nil, directory: directory)
        }
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 else { throw RuntimeError("Use an explicit local model:tag or absolute file path.") }
        var keys = parts[0].components(separatedBy: "/")
        if keys.count == 1 { keys.insert("library", at: 0) }
        if keys.count == 2 { keys.insert("registry.ollama.ai", at: 0) }
        keys.append(String(parts[1]))
        guard keys.count == 4, keys.allSatisfy(validKey) else { throw RuntimeError("Invalid local model tag.") }
        let store = URL(fileURLWithPath: root).resolvingSymlinksInPath()
        let manifest = store.appendingPathComponent("manifests/" + keys.joined(separator: "/")).resolvingSymlinksInPath()
        guard manifest.path.hasPrefix(store.path + "/manifests/"),
              let size = try? manifest.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), size.isRegularFile == true,
              (size.fileSize ?? Int.max) <= 1_048_576,
              let object = try JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any],
              let layers = object["layers"] as? [[String: Any]] else { throw RuntimeError("No valid local Ollama manifest for that tag.") }
        let models = layers.filter { $0["mediaType"] as? String == "application/vnd.ollama.image.model" }
        guard models.count == 1, !layers.contains(where: { ($0["mediaType"] as? String)?.hasSuffix(".adapter") == true }),
              let digest = models[0]["digest"] as? String, digest.hasPrefix("sha256:"), digest.utf8.count == 71,
              digest.dropFirst(7).allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            throw RuntimeError("Select a single GGUF layer without adapters.")
        }
        let sha = String(digest.dropFirst(7)).lowercased()
        let file = store.appendingPathComponent("blobs/sha256-" + sha).resolvingSymlinksInPath()
        guard file.path.hasPrefix(store.path + "/blobs/"), let bytes = models[0]["size"] as? Int, bytes > 0,
              let info = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              info.isRegularFile == true, info.fileSize == bytes else { throw RuntimeError("The cached GGUF layer is missing or incomplete.") }
        return BenchmarkModel(source: file, label: value, expectedSHA: sha, directory: false)
    }

    private static func validKey(_ key: String) -> Bool {
        !key.isEmpty && key != "." && key != ".." && key.utf8.count <= 255 && key.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0))
        }
    }

    struct Candidate: Encodable {
        let tag: String
        let variant: BenchmarkVariant
    }

    static func candidates(root: String = LibraryScanner.ollamaModelsDir) -> [Candidate] {
        guard let walker = FileManager.default.enumerator(atPath: root + "/manifests") else { return [] }
        var rows: [Candidate] = []
        for case let path as String in walker {
            let parts = path.components(separatedBy: "/")
            guard parts.count == 4 else { continue }
            walker.skipDescendants()
            let drop = parts[0] == "registry.ollama.ai" ? (parts[1] == "library" ? 2 : 1) : 0
            let tag = parts[drop...2].joined(separator: "/") + ":" + parts[3]
            if (try? select(tag, root: root)) != nil { rows.append(Candidate(tag: tag, variant: BenchmarkInspector.variant(tag))) }
        }
        return rows.sorted {
            $0.variant.preferred != $1.variant.preferred ? $0.variant.preferred : $0.tag < $1.tag
        }
    }

    /// No hard links into a live store, giant fallback copies or model-supplied code.
    func snapshot(at destination: URL, checkResources: () throws -> Void = {}) throws -> String {
        if !directory {
            let hash = try Self.cloneAndHash(source, to: destination, checkResources: checkResources)
            guard expectedSHA == nil || hash == expectedSHA else { throw RuntimeError("Cached weights do not match their expected digest.") }
            return hash
        }
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: false)
        return try directoryDigest { file in
            try Self.cloneAndHash(file, to: destination.appendingPathComponent(file.lastPathComponent), checkResources: checkResources)
        }
    }

    /// Keep the selection and manifest encoding identical for snapshots and passive cache lookups.
    func directoryDigest(_ digest: (URL) throws -> String) throws -> String {
        let files = try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        var hashes: [String: String] = [:]
        for file in files where ["json", "safetensors", "model", "txt", "jinja", "tiktoken"].contains(file.pathExtension) {
            try Task.checkCancellation()
            hashes[file.lastPathComponent] = try digest(file)
        }
        guard hashes["config.json"] != nil, hashes.keys.contains(where: { $0.hasSuffix(".safetensors") }) else {
            throw RuntimeError("A local snapshot requires config.json and safetensors weights.")
        }
        let data = try JSONSerialization.data(withJSONObject: hashes, options: .sortedKeys)
        return Self.hex(SHA256.hash(data: data))
    }

    static func hex(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }

    private static func cloneAndHash(_ file: URL, to dest: URL, checkResources: () throws -> Void) throws -> String {
        try Task.checkCancellation()
        let original = file.resolvingSymlinksInPath()
        guard try original.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
              clonefile(original.path, dest.path, 0) == 0 else {
            throw RuntimeError("Can’t make an isolated snapshot. Use regular files on the same APFS volume as the temporary directory.")
        }
        return try fileDigest(dest, checkResources: checkResources)
    }

    static func fileDigest(_ file: URL, checkResources: () throws -> Void = {}) throws -> String {
        // Foundation's bridged Data chunks can survive until the async job drains
        // its autorelease pool. Use one fixed buffer even for multi-GB checkpoints.
        let fd = open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw RuntimeError("Cannot open the file for verification.") }
        defer { close(fd) }
        _ = fcntl(fd, F_NOCACHE, 1)
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 4 << 20, alignment: 16)
        defer { buffer.deallocate() }
        var digest = SHA256()
        var nextCheck = ContinuousClock.now
        while true {
            try Task.checkCancellation()
            if ContinuousClock.now >= nextCheck {
                try checkResources()
                nextCheck = .now + .milliseconds(250)
            }
            let n = Darwin.read(fd, buffer.baseAddress, buffer.count)
            if n == 0 { break }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw RuntimeError("Cannot read the file for verification.") }
            digest.update(bufferPointer: UnsafeRawBufferPointer(start: buffer.baseAddress, count: n))
        }
        return hex(digest.finalize())
    }
}

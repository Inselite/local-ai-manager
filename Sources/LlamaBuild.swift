import Foundation

/// The generic Metal release and the NVIDIA-documented Dory fork are different
/// runtime targets. Only explicitly installed pins participate in auto-selection.
enum LlamaBuild: String, Codable, CaseIterable, Sendable {
    case standard, dory

    static let usage = "runtime list | runtime install standard|dory [--archive PATH] | runtime remove standard|dory"
    private static let revision = "c7a2009584dce855eb7dece379010e89f1ceb521"
    var version: String { self == .standard ? "b13753" : String(Self.revision.prefix(10)) }
    private var archiveURL: String {
        switch self {
        case .standard: return "https://github.com/ggml-org/llama.cpp/releases/download/\(version)/llama-\(version)-bin-macos-arm64.tar.gz"
        case .dory: return "https://codeload.github.com/shan18/llama.cpp/tar.gz/\(Self.revision)"
        }
    }
    private var archiveSHA: String {
        switch self {
        case .standard: return "5e08aa00d5271ac2382b47a6da26da26665672712fa42141ba4cf475a6e723b1"
        case .dory: return "29e2cb8129150a2fe2f25b2ca88434694994e7cf36000632b4cb757af8abbf87"
        }
    }

    func location(_ state: URL) -> URL {
        state.appendingPathComponent("llama.cpp/\(rawValue)-\(version)", isDirectory: true)
    }

    private struct Receipt: Codable {
        let archiveSHA256: String
        let files: [String: String]
    }
    private static let marker = "install.json"

    private func receipt(_ root: URL) throws -> Receipt {
        let file = root.appendingPathComponent(Self.marker)
        let info = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard info.isRegularFile == true, (info.fileSize ?? Int.max) <= 65536 else { throw RuntimeError("Invalid llama.cpp receipt.") }
        let receipt = try JSONDecoder().decode(Receipt.self, from: Data(contentsOf: file))
        guard receipt.archiveSHA256 == archiveSHA, receipt.files["llama-server"] != nil else {
            throw RuntimeError("Unrecognized llama.cpp package. Leave it in place and check the installation.")
        }
        return receipt
    }

    /// Catalog scans read only the small receipt. Full verification happens off the main actor.
    func installation(state: URL) -> RuntimeInstallation? {
        let root = location(state)
        guard root.resolvingSymlinksInPath().path == (root.path as NSString).standardizingPath,
              (try? receipt(root)) != nil else { return nil }
        let exe = root.appendingPathComponent("llama-server")
        guard (try? exe.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              FileManager.default.isExecutableFile(atPath: exe.path) else { return nil }
        return RuntimeInstallation(engine: .llamaCPP, path: root.resolvingSymlinksInPath().path, version: version,
                                   executable: exe.resolvingSymlinksInPath().path, llamaBuild: self)
    }

    private func manifest(_ root: URL) throws -> [String: String] {
        let fm = FileManager.default
        var files: [String: String] = [:]
        for file in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]) {
            try Task.checkCancellation()
            let name = file.lastPathComponent
            if name == Self.marker { continue }
            let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if info.isSymbolicLink == true {
                let target = try fm.destinationOfSymbolicLink(atPath: file.path)
                guard name.hasSuffix(".dylib"), target.hasSuffix(".dylib"), !target.contains("/"),
                      file.resolvingSymlinksInPath().deletingLastPathComponent().path == root.resolvingSymlinksInPath().path,
                      fm.fileExists(atPath: file.path) else { throw RuntimeError("Invalid llama.cpp library link.") }
                files[name] = "link:" + target
            } else {
                guard info.isRegularFile == true else { throw RuntimeError("Unexpected llama.cpp package content.") }
                files[name] = try BenchmarkModel.fileDigest(file)
            }
        }
        return files
    }

    func verify(_ root: URL) throws -> String {
        let expected = try receipt(root)
        guard try manifest(root) == expected.files, let digest = expected.files["llama-server"] else {
            throw RuntimeError("The managed llama.cpp files changed. Check the installation before using it.")
        }
        return digest
    }

    static func command(_ args: [String], history: BenchmarkHistory) async throws -> Data {
        func list() throws -> Data {
            try BenchmarkHistory.encode(allCases.compactMap { $0.installation(state: history.directory) })
        }
        if args == ["list"] { return try list() }
        guard args.count == 2 || (args.count == 4 && args[0] == "install" && args[2] == "--archive"),
              let build = Self(rawValue: args[1]), ["install", "remove"].contains(args[0]) else { throw RuntimeError(usage) }
        return try await history.exclusive {
            let root = build.location(history.directory)
            if args[0] == "install" {
                try await build.install(root, archive: args.count == 4 ? AppPaths.expand(args[3]) : nil)
            } else {
                guard build.installation(state: history.directory) != nil else { throw RuntimeError("No managed installation to remove.") }
                _ = try build.verify(root)
                try FileManager.default.trashItem(at: root, resultingItemURL: nil)
            }
            return try list()
        }
    }

    private func install(_ root: URL, archive: String?) async throws {
        let fm = FileManager.default
        let parent = root.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard parent.resolvingSymlinksInPath().path == (parent.path as NSString).standardizingPath else {
            throw RuntimeError("Cannot install into a redirected runtime folder.")
        }
        if fm.fileExists(atPath: root.path) {
            guard installation(state: parent.deletingLastPathComponent()) != nil else { throw RuntimeError("Refusing to replace an existing folder.") }
            _ = try verify(root)
            return
        }
        let work = parent.appendingPathComponent(".install-" + UUID().uuidString)
        try fm.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: work) }
        let package = work.appendingPathComponent("package")
        try fm.createDirectory(at: package, withIntermediateDirectories: false)
        let tar = work.appendingPathComponent("download.tar.gz")
        if let archive {
            let source = URL(fileURLWithPath: archive).resolvingSymlinksInPath()
            let info = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard archive.hasPrefix("/"), info.isRegularFile == true, (info.fileSize ?? Int.max) <= 64 << 20 else {
                throw RuntimeError("Choose the pinned release archive by absolute path.")
            }
            try fm.copyItem(at: source, to: tar)
        } else {
            try await run("/usr/bin/curl", ["-q", "-fsSL", "--proto", "=https", "--proto-redir", "=https", "--max-time", "180",
                                            "--max-filesize", "67108864", "-o", tar.path, archiveURL], in: work)
        }
        guard try BenchmarkModel.fileDigest(tar) == archiveSHA else { throw RuntimeError("Wrong llama.cpp archive digest. Nothing installed.") }
        try await run("/usr/bin/tar", ["-xzf", tar.path], in: work)
        switch self {
        case .standard:
            let source = work.appendingPathComponent("llama-" + version)
            for file in try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) {
                let name = file.lastPathComponent
                if name == "llama-server" || name == "LICENSE" || name.hasSuffix(".dylib") {
                    try fm.moveItem(at: file, to: package.appendingPathComponent(name))
                }
            }
        case .dory:
            guard let cmake = AppPaths.firstExecutable(["/opt/homebrew/bin/cmake", "/usr/local/bin/cmake"]) else {
                throw RuntimeError("The Dory build requires CMake and Xcode Command Line Tools.")
            }
            let source = "llama.cpp-" + Self.revision
            try await run(cmake, ["-S", source, "-B", "build", "-DCMAKE_BUILD_TYPE=Release", "-DCMAKE_OSX_ARCHITECTURES=arm64",
                "-DGGML_METAL=ON", "-DGGML_METAL_EMBED_LIBRARY=ON", "-DGGML_BLAS=ON", "-DGGML_BLAS_VENDOR=Apple",
                "-DBUILD_SHARED_LIBS=OFF", "-DLLAMA_BUILD_COMMIT=" + version, "-DLLAMA_BUILD_NUMBER=0", "-DLLAMA_BUILD_SERVER=ON",
                "-DLLAMA_BUILD_TESTS=OFF", "-DLLAMA_BUILD_EXAMPLES=OFF", "-DLLAMA_BUILD_APP=OFF", "-DLLAMA_OPENSSL=OFF",
                "-DLLAMA_BUILD_UI=OFF", "-DLLAMA_USE_PREBUILT_UI=OFF", "-DFETCHCONTENT_FULLY_DISCONNECTED=ON"], in: work)
            try await run(cmake, ["--build", "build", "--target", "llama-server", "--parallel", "5"], in: work)
            try fm.moveItem(at: work.appendingPathComponent("build/bin/llama-server"), to: package.appendingPathComponent("llama-server"))
            try fm.copyItem(at: work.appendingPathComponent(source + "/LICENSE"), to: package.appendingPathComponent("LICENSE"))
        }
        let binary = package.appendingPathComponent("llama-server")
        try await run(binary.path, ["--version"], in: work)
        let receipt = try Receipt(archiveSHA256: archiveSHA, files: manifest(package))
        try BenchmarkHistory.encode(receipt).write(to: package.appendingPathComponent(Self.marker), options: .withoutOverwriting)
        try Task.checkCancellation()
        try fm.moveItem(at: package, to: root)
    }

    private func run(_ tool: String, _ args: [String], in work: URL) async throws {
        try Task.checkCancellation()
        let env = ["HOME": work.path, "TMPDIR": work.path, "CFFIXED_USER_HOME": work.path,
                   "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"]
        let binary = URL(fileURLWithPath: tool)
        let process = try BenchmarkChild(binary: binary, arguments: args, environment: env, home: work)
        let deadline = ContinuousClock.now + .seconds(900)
        do {
            while process.running && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(100)) }
            let finished = !process.running
            await process.stop()
            guard finished, process.exitedSuccessfully else {
                throw RuntimeError("llama.cpp installation failed during \(binary.lastPathComponent) \(args.first ?? ""). Nothing installed.")
            }
        } catch {
            await process.stop()
            throw error
        }
    }
}

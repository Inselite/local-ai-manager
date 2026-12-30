import Foundation
import Darwin

struct OwnedServerChecks {
    @MainActor
    static func run(home: String) throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: home, isDirectory: true).resolvingSymlinksInPath()
            .appendingPathComponent("owned-server-check-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let modelRoot = root.appendingPathComponent("models ; not a command", isDirectory: true)
        try fm.createDirectory(at: modelRoot, withIntermediateDirectories: true)
        let gguf = root.appendingPathComponent("model ; $(not-a-command).gguf")
        try Data("GGUFsynthetic fixture, never launched".utf8).write(to: gguf)
        let invalid = root.appendingPathComponent("bad.gguf")
        try Data("not GGUF".utf8).write(to: invalid)
        let alias = root.appendingPathComponent("alias.gguf")
        try fm.createSymbolicLink(at: alias, withDestinationURL: gguf)
        let endpoint = URL(string: "http://127.0.0.1:18473")!
        func profile(_ engine: RuntimeID, model: String? = nil, context: Int? = nil,
                     endpoint: URL? = nil, executable: String? = nil, id: String = "synthetic") -> RuntimeProfile {
            RuntimeProfile(id: id, engine: engine, endpoint: endpoint ?? URL(string: "http://127.0.0.1:18473")!,
                           model: model, context: context, executable: executable)
        }
        func rejected(_ operation: () throws -> Void) throws {
            do { try operation() }
            catch { return }
            throw RuntimeError("An unsafe owned-server profile was accepted.")
        }
        let bind = ["--host", "127.0.0.1", "--port", "18473"]
        let llama = try OwnedServers.arguments(for: profile(.llamaCPP, model: gguf.path, context: 4096))
        precondition(llama == ["--model", gguf.path, "--offline"] + bind + ["--ctx-size", "4096"])
        let linked = try OwnedServers.arguments(for: profile(.llamaCPP, model: alias.path))
        precondition(linked == ["--model", gguf.path, "--offline"] + bind)
        let ds4 = try OwnedServers.arguments(for: profile(.ds4, model: gguf.path, context: 8192))
        precondition(ds4 == ["-m", gguf.path] + bind + ["--ctx", "8192"])
        let defaultDS4 = try OwnedServers.arguments(for: profile(.ds4, model: gguf.path))
        precondition(defaultDS4 == ["-m", gguf.path] + bind)
        let mlxGuards = ["--no-plugins", "--no-vision", "--no-drafter", "--no-mtp",
                         "--no-pld", "--no-warmup-eager", "--log-file", "off"]
        let mlxDirectory = try OwnedServers.arguments(for: profile(.mlxServe, model: modelRoot.path, context: 16384))
        precondition(mlxDirectory == ["--serve", "--model", modelRoot.path] + bind + ["--ctx-size", "16384"] + mlxGuards)
        let mlxGGUF = try OwnedServers.arguments(for: profile(.mlxServe, model: alias.path))
        precondition(mlxGGUF == ["--serve", "--model", gguf.path] + bind + mlxGuards)
        let basalt = try OwnedServers.arguments(for: profile(.basalt, model: modelRoot.path))
        precondition(basalt == ["serve", "--rest", "--model-path", modelRoot.path, "--pin-model",
                                "--no-default-config", "--no-cloud-fallback", "--no-update-check",
                                "--session-log", "off"] + bind)
        let omlx = try OwnedServers.arguments(for: profile(.omlx, model: modelRoot.path, id: "../../escape"))
        precondition(Array(omlx.prefix(4)) == ["serve", "--model-dir", modelRoot.path, "--base-path"])
        precondition(Array(omlx.suffix(4)) == bind)
        let base = URL(fileURLWithPath: omlx[4])
        precondition(base.lastPathComponent == "omlx")
        precondition(base.deletingLastPathComponent().lastPathComponent == "2e2e2f2e2e2f657363617065")
        precondition(base.path.contains("/Library/Application Support/Local AI Manager/owned-servers/omlx/"))

        let genie = try OwnedServers.arguments(for: profile(.genie, model: alias.path, context: 4096))
        precondition(genie.contains(gguf.path) && genie.contains("127.0.0.1") && genie.contains("--no-speculative"))
        try rejected { _ = try OwnedServers.arguments(for: profile(.rapidMLX, model: alias.path)) }
        try rejected { _ = try OwnedServers.arguments(for: profile(.rapidMLX, model: "org/model")) }
        let config = modelRoot.appendingPathComponent("config.json")
        try Data(#"{"model_type":"embedding_gemma2"}"#.utf8).write(to: config)
        try rejected { _ = try OwnedServers.arguments(for: profile(.rapidMLX, model: modelRoot.path)) }
        try Data("fixture".utf8).write(to: modelRoot.appendingPathComponent("model.safetensors"))
        let embedding = try OwnedServers.arguments(for: profile(.rapidMLX, model: modelRoot.path))
        precondition(embedding.contains("--embedding-model") && embedding.contains(modelRoot.path) && embedding.contains("--disable-model-downloads"))
        try Data(#"{"model_type":"embedding_gemma2","quantization":{"bits":8,"group_size":64}}"#.utf8).write(to: config)
        try rejected { _ = try OwnedServers.arguments(for: profile(.rapidMLX, model: modelRoot.path)) }
        try Data(#"{"model_type":"qwen3"}"#.utf8).write(to: config)
        let rapid = try OwnedServers.arguments(for: profile(.rapidMLX, model: modelRoot.path))
        precondition(rapid.contains("--no-telemetry") && rapid.contains("127.0.0.1") && !rapid.contains("--embedding-model") && rapid.contains("--disable-model-downloads"))
        for engine in RuntimeID.allCases where ![.basalt, .llamaCPP, .omlx, .ds4, .mlxServe, .rapidMLX, .genie].contains(engine) {
            try rejected { _ = try OwnedServers.arguments(for: profile(engine, model: gguf.path)) }
        }
        for engine in [RuntimeID.basalt, .omlx, .rapidMLX] {
            try rejected { _ = try OwnedServers.arguments(for: profile(engine, model: modelRoot.path, context: 4096)) }
            try rejected { _ = try OwnedServers.arguments(for: profile(engine, model: gguf.path)) }
        }
        for context in [-1, 0, Int(Int32.max) + 1, Int.max] {
            try rejected { _ = try OwnedServers.arguments(for: profile(.llamaCPP, model: gguf.path, context: context)) }
            try rejected { _ = try OwnedServers.arguments(for: profile(.ds4, model: gguf.path, context: context)) }
            try rejected { _ = try OwnedServers.arguments(for: profile(.mlxServe, model: modelRoot.path, context: context)) }
        }
        for model in [nil, "", "org/model", "~/model.gguf", "https://example.com/model.gguf", invalid.path,
                      modelRoot.path, root.appendingPathComponent("missing.gguf").path] as [String?] {
            try rejected { _ = try OwnedServers.arguments(for: profile(.llamaCPP, model: model)) }
        }
        for model in [nil, "", "org/model", "~/models", "https://example.com/model.gguf", invalid.path,
                      root.appendingPathComponent("missing").path, modelRoot.path + "\0"] as [String?] {
            try rejected { _ = try OwnedServers.arguments(for: profile(.mlxServe, model: model)) }
        }
        let wrongExtension = root.appendingPathComponent("model.bin")
        try Data("GGUFfixture".utf8).write(to: wrongExtension)
        try rejected { _ = try OwnedServers.arguments(for: profile(.ds4, model: wrongExtension.path)) }
        try rejected { _ = try OwnedServers.arguments(for: profile(.mlxServe, model: wrongExtension.path)) }
        for value in ["http://127.0.0.1", "http://127.0.0.1:0", "http://127.0.0.1:65536",
                      "https://127.0.0.1:18473", "http://localhost:18473", "http://[::1]:18473",
                      "http://127.0.0.2:18473", "http://0.0.0.0:18473", "http://example.com:18473",
                      "http://127.0.0.1:18473/", "http://127.0.0.1:18473/v1", "http://127.0.0.1:18473?x",
                      "http://127.0.0.1:18473#x", "http://user:pass@127.0.0.1:18473",
                      "http://127.1:18473", "http://2130706433:18473"] {
            // Some Foundation versions reject an out-of-range URL during construction itself.
            if let url = URL(string: value) {
                try rejected { _ = try OwnedServers.arguments(for: profile(.llamaCPP, model: gguf.path, endpoint: url)) }
                try rejected { _ = try OwnedServers.arguments(for: profile(.mlxServe, model: modelRoot.path, endpoint: url)) }
            }
        }
        for id in ["", "line\nbreak", String(repeating: "a", count: 129)] {
            try rejected { _ = try OwnedServers.arguments(for: profile(.llamaCPP, model: gguf.path, id: id)) }
            try rejected { _ = try OwnedServers.arguments(for: profile(.mlxServe, model: gguf.path, id: id)) }
        }
        for port in [Int.min, -1, 0, 65536, Int.max] { precondition(!OwnedServers.portIsFree(port)) }
        try checkReservedPort(wildcard: false)
        try checkReservedPort(wildcard: true)

        let owned = OwnedServers()
        precondition(owned.pid("not-owned") == nil)
        try rejected { try owned.stop("not-owned") }
        // Every start here is rejected before Process.run; no executable, engine or shell is launched.
        for path in [nil, "llama-server", "/bin/sh", root.appendingPathComponent("missing/llama-server").path] as [String?] {
            try rejected { _ = try owned.start(profile(.llamaCPP, model: gguf.path, endpoint: endpoint, executable: path)) }
        }
        let fake = root.appendingPathComponent("llama-server")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: fake)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)
        try rejected { _ = try owned.start(profile(.llamaCPP, model: gguf.path, executable: fake.path)) }
        let fakeOMLX = root.appendingPathComponent("omlx")
        try Data("#!/bin/sh\nexec arbitrary-command\n".utf8).write(to: fakeOMLX)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeOMLX.path)
        try rejected { _ = try owned.start(profile(.omlx, model: modelRoot.path, executable: fakeOMLX.path)) }
        let fakeRapid = root.appendingPathComponent("rapid-mlx")
        try fm.copyItem(at: fakeOMLX, to: fakeRapid)
        try rejected { _ = try OwnedServers.executable(for: profile(.rapidMLX, executable: fakeRapid.path)) }
        let disguised = root.appendingPathComponent("llama-symlink/llama-server")
        try fm.createDirectory(at: disguised.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: disguised, withDestinationURL: fakeOMLX)
        try rejected { _ = try owned.start(profile(.llamaCPP, model: gguf.path, executable: disguised.path)) }
        for path in [nil, "mlx-serve", "/bin/sh", root.appendingPathComponent("missing/mlx-serve").path] as [String?] {
            try rejected { _ = try owned.start(profile(.mlxServe, model: modelRoot.path, executable: path)) }
        }
        let fakeMLXServe = root.appendingPathComponent("scripts/mlx-serve")
        try fm.createDirectory(at: fakeMLXServe.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: fakeMLXServe)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeMLXServe.path)
        try rejected { _ = try owned.start(profile(.mlxServe, model: modelRoot.path, executable: fakeMLXServe.path)) }
        let pythonMLXServe = root.appendingPathComponent("python/mlx-serve")
        try fm.createDirectory(at: pythonMLXServe.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/usr/bin/python3\nimport sys\n".utf8).write(to: pythonMLXServe)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: pythonMLXServe.path)
        try rejected { _ = try OwnedServers.executable(for: profile(.mlxServe, executable: pythonMLXServe.path)) }
        let nativeMLXServe = root.appendingPathComponent("native/mlx-serve")
        try fm.createDirectory(at: nativeMLXServe.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Header-only fixtures exercise inspection, never Process.run.
        try Data([0xcf, 0xfa, 0xed, 0xfe]).write(to: nativeMLXServe)
        try rejected { _ = try OwnedServers.executable(for: profile(.mlxServe, executable: nativeMLXServe.path)) }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: nativeMLXServe.path)
        let nativeResolved = try OwnedServers.executable(for: profile(.mlxServe, executable: nativeMLXServe.path))
        precondition(nativeResolved == nativeMLXServe)
        let mlxServeAlias = root.appendingPathComponent("mlx-serve")
        try fm.createSymbolicLink(at: mlxServeAlias, withDestinationURL: nativeMLXServe)
        let aliasResolved = try OwnedServers.executable(for: profile(.mlxServe, executable: mlxServeAlias.path))
        precondition(aliasResolved == nativeMLXServe)
        try fm.removeItem(at: mlxServeAlias)
        try fm.createSymbolicLink(at: mlxServeAlias, withDestinationURL: fakeOMLX)
        try rejected { _ = try OwnedServers.executable(for: profile(.mlxServe, executable: mlxServeAlias.path)) }
        precondition(owned.pid("synthetic") == nil)
    }

    @MainActor
    private static func checkReservedPort(wildcard: Bool) throws {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw RuntimeError("Cannot create isolated socket fixture.") }
        defer { Darwin.close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: wildcard ? 0 : UInt32(0x7f000001).bigEndian)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { throw RuntimeError("Cannot bind isolated socket fixture.") }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let read = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getsockname(descriptor, $0, &length) }
        }
        guard read == 0 else { throw RuntimeError("Cannot inspect isolated socket fixture.") }
        let port = Int(UInt16(bigEndian: address.sin_port))
        // A reserved socket is a conflict even before it listens. No fixed service port is used.
        precondition(port > 0 && !OwnedServers.portIsFree(port))
    }
}

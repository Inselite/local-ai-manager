import Foundation

enum LlamaBuildChecks {
    @MainActor static func run(home: String) async throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: home).appendingPathComponent("managed-llama")
        let state = root.appendingPathComponent("state")
        let history = BenchmarkHistory(directory: state)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let bad = root.appendingPathComponent("unexpected.tar.gz")
        try Data("not a release".utf8).write(to: bad)
        for args in [["install", "../standard"], ["install", "dory", "--archive", bad.path], ["remove", "standard"]] {
            do { _ = try await LlamaBuild.command(args, history: history); preconditionFailure("Invalid runtime operation succeeded") }
            catch is RuntimeError {}
        }
        let list = try await LlamaBuild.command(["list"], history: history)
        precondition(String(decoding: list, as: UTF8.self) == "[]")
        let leftovers = try fm.contentsOfDirectory(atPath: state.appendingPathComponent("llama.cpp").path)
        precondition(leftovers.isEmpty)
        try await history.exclusive {
            do { _ = try await LlamaBuild.command(["remove", "standard"], history: history); preconditionFailure("Lock ignored") }
            catch let error as RuntimeError { precondition(error.message.contains("in progress")) }
        }
        func fixture(_ build: LlamaBuild) throws -> RuntimeInstallation {
            let folder = build.location(state)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let server = folder.appendingPathComponent("llama-server")
            // Native header for path validation only; never launch it.
            try Data([0xcf, 0xfa, 0xed, 0xfe]).write(to: server)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: server.path)
            precondition(build.installation(state: state) == nil, "A bare executable must not imply a managed package")
            return RuntimeInstallation(engine: .llamaCPP, path: folder.path, version: build.version,
                                       executable: server.resolvingSymlinksInPath().path, llamaBuild: build)
        }
        let standard = try fixture(.standard), dory = try fixture(.dory)
        let first = try BenchmarkServer.resolve(.llamaCPP, family: "dory2", installations: [standard, dory])
        let second = try BenchmarkServer.resolve(.llamaCPP, family: "qwen4exp", installations: [dory, standard])
        precondition(first.binary.path == dory.executable && second.binary.path == standard.executable)
        for (family, wrong) in [("dory2", standard), ("muse-glimmer", dory)] {
            do { _ = try BenchmarkServer.resolve(.llamaCPP, family: family, installations: [wrong]); preconditionFailure("Wrong fork selected") }
            catch is RuntimeError {}
        }
        do { _ = try await LlamaBuild.command(["install", "standard"], history: history); preconditionFailure("Replaced unowned server") }
        catch is RuntimeError {}
        precondition(fm.fileExists(atPath: second.binary.path))
        print("PASS: managed llama.cpp routing, unowned files, archive rejection and lifecycle lock")
    }
}

import Foundation

@MainActor enum ProfileEditChecks {
    private static func rejects(_ action: () throws -> Void) {
        do { try action(); preconditionFailure("Expected profile edit rejection") } catch {}
    }

    private static func requireBytes(_ url: URL, equal expected: Data) throws {
        let actual = try Data(contentsOf: url)
        precondition(actual == expected)
    }

    static func run(home: String) throws {
        let root = URL(fileURLWithPath: home).appendingPathComponent("profile-edit-checks", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = RuntimeProfiles(url: root.appendingPathComponent("servers.json"))
        let missing = try file.snapshot()
        precondition(missing.profiles.isEmpty && !FileManager.default.fileExists(atPath: file.url.path))
        let first = try ServerProfileEditor.makeProfile(name: " Local ", engine: .llamaCPP,
                                                        endpoint: " http://127.0.0.1:18080 ", model: "",
                                                        context: "", executable: "", managed: false)
        precondition(first.id == "Local" && !first.isLaunchable)
        try file.save(first, replacing: nil, from: missing)
        let created = try file.read()
        precondition(created == [first])
        // A second editor opened before the file existed must not overwrite its creator.
        let createdBytes = try Data(contentsOf: file.url)
        rejects { try file.save(first, replacing: nil, from: missing) }
        try requireBytes(file.url, equal: createdBytes)

        let raw = Data("""
        [
          {"id":"Local","engine":"llama.cpp","endpoint":"http://127.0.0.1:18080","model":"/old.gguf","notes":{"owner":"user","values":[true,7,"x"]}},
          {"id":"Other","engine":"openai","endpoint":"https://example.invalid/v1","future_flag":true}
        ]
        """.utf8)
        try raw.write(to: file.url)
        let snapshot = try file.snapshot()
        // Merely opening (and abandoning) an editor leaves even formatting untouched.
        try requireBytes(file.url, equal: raw)
        let revised = try ServerProfileEditor.makeProfile(name: "Renamed", engine: .llamaCPP,
                                                          endpoint: "http://127.0.0.1:18081", model: "",
                                                          context: "", executable: "", managed: false)
        try file.save(revised, replacing: snapshot.profiles[0], from: snapshot)
        let persisted = try Data(contentsOf: file.url)
        let objects = try JSONSerialization.jsonObject(with: persisted) as! [[String: Any]]
        let originalObjects = try JSONSerialization.jsonObject(with: raw) as! [[String: Any]]
        precondition(NSDictionary(dictionary: objects[0]["notes"] as! [String: Any]) == NSDictionary(dictionary: originalObjects[0]["notes"] as! [String: Any]))
        precondition(NSDictionary(dictionary: objects[1]) == NSDictionary(dictionary: originalObjects[1]))
        precondition(objects[0]["model"] == nil && objects[0]["id"] as? String == "Renamed")
        rejects { try file.save(nil, replacing: snapshot.profiles[0], from: snapshot) }
        try requireBytes(file.url, equal: persisted)

        // Even a concurrent formatting-only edit is not silently discarded.
        let beforeExternalEdit = try file.snapshot()
        let external = persisted + Data("\n".utf8)
        try external.write(to: file.url)
        rejects { try file.save(nil, replacing: revised, from: beforeExternalEdit) }
        try requireBytes(file.url, equal: external)
        let fresh = try file.snapshot()
        try file.save(nil, replacing: revised, from: fresh)
        let remaining = try file.read()
        precondition(remaining == [snapshot.profiles[1]])
        let afterRemoval = try JSONSerialization.jsonObject(with: Data(contentsOf: file.url)) as! [[String: Any]]
        precondition(NSDictionary(dictionary: afterRemoval[0]) == NSDictionary(dictionary: originalObjects[1]))

        let duplicate = RuntimeProfile(id: "Another", engine: .openAI, endpoint: remaining[0].endpoint)
        let current = try file.snapshot()
        let untouched = try Data(contentsOf: file.url)
        rejects { try file.save(duplicate, replacing: nil, from: current) }
        try requireBytes(file.url, equal: untouched)
        let broken = Data("[{not valid json]".utf8)
        try broken.write(to: file.url)
        rejects { _ = try file.snapshot() }
        rejects { try file.save(revised, replacing: nil, from: current) }
        try requireBytes(file.url, equal: broken)

        for invalid in ["0", "-1", "abc", "2147483648"] {
            rejects {
                _ = try ServerProfileEditor.makeProfile(name: "MLX", engine: .mlxServe,
                                                         endpoint: "http://127.0.0.1:18082", model: "/models/local",
                                                         context: invalid, executable: "/bin/mlx-serve", managed: true)
            }
        }
        let mlx = try ServerProfileEditor.makeProfile(name: "MLX", engine: .mlxServe,
                                                       endpoint: "http://127.0.0.1:18082", model: "/models/local",
                                                       context: "4096", executable: "/bin/mlx-serve", managed: true)
        precondition(mlx.engine == .mlxServe && mlx.context == 4096 && mlx.isLaunchable)
        let gguf = try ServerProfileEditor.makeProfile(name: "GGUF", engine: .mlxServe,
                                                       endpoint: "http://127.0.0.1:18083", model: "/models/local.gguf",
                                                       context: "", executable: "/bin/mlx-serve", managed: true)
        precondition(gguf.model == "/models/local.gguf" && gguf.context == nil)
        rejects {
            _ = try ServerProfileEditor.makeProfile(name: "Remote", engine: .mlxServe,
                                                     endpoint: "https://example.invalid", model: "/models/local",
                                                     context: "", executable: "/bin/mlx-serve", managed: true)
        }
        rejects {
            _ = try ServerProfileEditor.makeProfile(name: "Remote model", engine: .mlxServe,
                                                     endpoint: "http://127.0.0.1:18083", model: "org/repository",
                                                     context: "", executable: "/bin/mlx-serve", managed: true)
        }
        rejects {
            _ = try ServerProfileEditor.makeProfile(name: "Command", engine: .openAI,
                                                     endpoint: "http://127.0.0.1:18084", model: "/models/local",
                                                     context: "", executable: "/bin/sh", managed: true)
        }
        print("PASS: profile edits preserve unknown fields, cancel is read-only, stale edits reject, validated add/remove and MLX-Serve context")
    }
}

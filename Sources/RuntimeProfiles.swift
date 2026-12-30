import Foundation

struct RuntimeProfiles {
    let url: URL

    struct Snapshot {
        fileprivate let data: Data?
        let profiles: [RuntimeProfile]
    }

    func read() throws -> [RuntimeProfile] {
        try snapshot().profiles
    }

    /// Opening an editor is read-only, including when the file does not exist.
    func snapshot() throws -> Snapshot {
        guard let data = try contents() else { return Snapshot(data: nil, profiles: []) }
        return Snapshot(data: data, profiles: try Self.decode(data))
    }

    private func contents() throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    private static func decode(_ data: Data) throws -> [RuntimeProfile] {
        guard data.count <= 1_048_576,
              let profiles = try? JSONDecoder().decode([RuntimeProfile].self, from: data) else {
            throw RuntimeError("Check runtime_servers.json. Expected an array of server profiles. The previous configuration was kept.")
        }
        try validate(profiles)
        return profiles
    }

    /// Replace only the explicitly edited entry. Unrecognized fields and all other
    /// entries survive; an external change requires reopening rather than merging guesses.
    func save(_ profile: RuntimeProfile?, replacing original: RuntimeProfile?, from snapshot: Snapshot) throws {
        guard profile != nil || original != nil else { throw RuntimeError("Choose a profile to save or remove.") }
        var profiles = snapshot.profiles
        let index: Int?
        if let original {
            guard let found = profiles.firstIndex(of: original) else {
                throw RuntimeError("This profile changed. Close and reopen the editor.")
            }
            index = found
            if let profile { profiles[found] = profile } else { profiles.remove(at: found) }
        } else {
            index = nil
            if let profile { profiles.append(profile) }
        }
        try Self.validate(profiles)

        var entries: [[String: Any]] = try snapshot.data.map {
            guard let entries = try JSONSerialization.jsonObject(with: $0) as? [[String: Any]] else {
                throw RuntimeError("The server profile file is not an array of objects.")
            }
            return entries
        } ?? []
        if let profile {
            var entry: [String: Any] = index.map { entries[$0] } ?? [:]
            // JSONEncoder owns the known-field representation, including URLs.
            let encoded = try JSONEncoder().encode(profile)
            guard let fields = try JSONSerialization.jsonObject(with: encoded) as? [String: Any] else {
                throw RuntimeError("Could not encode the server profile.")
            }
            for key in ["id", "engine", "endpoint", "model", "context", "executable"] { entry[key] = fields[key] }
            if let index { entries[index] = entry } else { entries.append(entry) }
        } else if let index { entries.remove(at: index) }
        var data = try JSONSerialization.data(withJSONObject: entries, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        data.append(0x0A)
        _ = try Self.decode(data)

        // Coordinate cooperating editors, then compare the exact original bytes inside
        // the write accessor. No file is created by taking a snapshot or cancelling.
        var coordinationError: NSError?
        var result: Result<Void, Error>?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { coordinatedURL in
            result = Result {
                guard try contents() == snapshot.data else {
                    throw RuntimeError("The server profile file changed while this editor was open. Close and reopen it; no changes were saved.")
                }
                try data.write(to: coordinatedURL, options: snapshot.data == nil ? .withoutOverwriting : .atomic)
            }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw RuntimeError("Could not coordinate saving the server profile file.") }
        try result.get()
    }

    /// Create only on explicit request. Never overwrite an unreadable or concurrently edited file.
    func createIfMissing() throws {
        if !FileManager.default.fileExists(atPath: url.path) {
            try Data("[]\n".utf8).write(to: url, options: .withoutOverwriting)
        }
    }

    static func validate(_ profiles: [RuntimeProfile]) throws {
        guard profiles.count <= 64 else { throw RuntimeError("Configure at most 64 server profiles.") }
        var names = Set<String>()
        var endpoints = Set<String>()
        for profile in profiles {
            let id = profile.id
            guard id == id.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty, id.count <= 80,
                  id.rangeOfCharacter(from: .controlCharacters) == nil, names.insert(id.lowercased()).inserted else {
                throw RuntimeError("Choose a unique, nonempty name for each server profile.")
            }
            let engine = RuntimeCatalog.descriptor(profile.engine)
            guard engine.family != .builtIn else {
                throw RuntimeError("\(engine.name) is already managed. Use its own settings instead of a duplicate profile.")
            }
            let url = profile.endpoint
            guard let host = url.host?.lowercased(), !host.isEmpty,
                  let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
                  (1...65535).contains(profile.port), url.user == nil, url.password == nil,
                  url.query == nil, url.fragment == nil else {
                throw RuntimeError("\(id): use an HTTP or HTTPS server address without embedded credentials, query or fragment.")
            }
            // Two local engines cannot be distinguished by a shared listener. This
            // includes localhost aliases and profiles declared before either starts.
            let key = profile.isLocal ? "loopback:\(profile.port)" : "\(scheme)://\(host):\(profile.port)\(url.path)"
            guard endpoints.insert(key).inserted else {
                throw RuntimeError("\(id): duplicate endpoint on port \(profile.port). Choose a different server port.")
            }
            if let context = profile.context, !(1...Int(Int32.max)).contains(context) {
                throw RuntimeError("\(id): the context window must be a positive token count.")
            }
            if let path = profile.executable {
                guard engine.actions.contains(.start), path.hasPrefix("/"), profile.isLocal, let port = url.port,
                      url.absoluteString == "http://127.0.0.1:\(port)" else {
                    throw RuntimeError("\(id): a launch profile needs a supported local CLI and http://127.0.0.1:PORT.")
                }
                guard let model = profile.model, model.hasPrefix("/") else {
                    throw RuntimeError("\(id): specify an absolute local model path for a managed server.")
                }
                if profile.context != nil && ![.llamaCPP, .ds4, .mlxServe, .genie].contains(profile.engine) {
                    throw RuntimeError("\(id): this server does not support a context override at launch.")
                }
            } else if profile.context != nil && !(profile.isLocal && [.lmStudio, .llmster].contains(profile.engine)) {
                throw RuntimeError("\(id): a context override needs a supported local launch or LM Studio profile.")
            }
        }
    }
}

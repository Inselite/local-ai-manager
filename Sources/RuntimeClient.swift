import Foundation
import Darwin

/// The injected transport must not follow redirects or supply credentials. The
/// production transport enforces both rules and bounds the body while streaming.
protocol RuntimeHTTPTransport: Sendable {
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> RuntimeHTTPResponse
}

struct RuntimeHTTPResponse: Sendable {
    let data: Data
    let response: HTTPURLResponse
}

final class RuntimeHTTPPolicy: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        // TLS server trust still receives the system's normal certificate checks.
        // HTTP auth, client certificates and credentials from the keychain do not.
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}

struct RuntimeURLSessionTransport: RuntimeHTTPTransport {
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> RuntimeHTTPResponse {
        try Task.checkCancellation()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        if request.url?.host == "127.0.0.1" { configuration.connectionProxyDictionary = [:] }
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = request.timeoutInterval
        configuration.timeoutIntervalForResource = request.timeoutInterval
        let session = URLSession(configuration: configuration, delegate: RuntimeHTTPPolicy(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw RuntimeClientFailure.protocolMismatch }
        guard response.expectedContentLength <= Int64(maximumResponseBytes) else {
            throw RuntimeClientFailure.tooLarge
        }
        var data = Data()
        data.reserveCapacity(min(maximumResponseBytes, 16_384))
        for try await byte in bytes {
            try Task.checkCancellation()
            guard data.count < maximumResponseBytes else { throw RuntimeClientFailure.tooLarge }
            data.append(byte)
        }
        try Task.checkCancellation()
        return RuntimeHTTPResponse(data: data, response: http)
    }
}

private struct RuntimeHTTPNotFound: Error {}

private struct RuntimeClientFailure: Error, Sendable {
    let health: RuntimeHealth
    let message: String

    static let protocolMismatch = Self(health: .incompatible, message: "The server did not return the expected runtime JSON protocol. Check the runtime type, server root and server version.")
    static let tooLarge = Self(health: .incompatible, message: "The runtime response exceeded the 2 MiB limit. Reduce the server's model listing before retrying.")
}

/// HTTP-only access to explicitly configured endpoints; never discovers a target,
/// launches software, downloads a model or retries a mutation.
///
/// `models` contains canonical cached/advertised model IDs. For LM Studio and
/// llmster, `loaded` contains native instance IDs, NOT model keys: pass precisely
/// one of those IDs to `unload`. Basalt's `loaded` contains the current canonical
/// repo ID; Basalt has no supported unload operation. Strata's `loaded` contains
/// only the model ID explicitly reported loaded by its native telemetry.
/// Compatible model listings
/// do not establish loaded state and always leave `loaded` empty.
struct RuntimeClient: Sendable {
    private let transport: any RuntimeHTTPTransport
    private static let maximumResponseBytes = 2 * 1024 * 1024

    init() { transport = RuntimeURLSessionTransport() }
    init(transport: any RuntimeHTTPTransport) { self.transport = transport }

    /// MLX-LM loads before binding, while MLX-VLM can answer /v1/models even
    /// after its background preload failed. A cached entry is not a ready model.
    private func mlxObservation(_ profile: RuntimeProfile) async throws -> RuntimeObservation {
        let health: [String: Any]
        do { health = try await request(profile, path: "health") }
        catch is RuntimeHTTPNotFound { health = [:] } // older MLX-LM only offers /v1/models
        let vision = health["model_ready"] != nil || health["preload_in_progress"] != nil || health["preload_failures"] != nil
        var loaded: [String] = []
        if vision {
            if let failures = health["preload_failures"] as? [String: Any], !failures.isEmpty {
                return RuntimeObservation(health: .failed, message: "MLX-VLM couldn’t preload the model. Check the server log.")
            }
            guard let ready = health["model_ready"] as? NSNumber, CFGetTypeID(ready) == CFBooleanGetTypeID(),
                  let warming = health["preload_in_progress"] as? NSNumber, CFGetTypeID(warming) == CFBooleanGetTypeID()
            else { throw RuntimeClientFailure.protocolMismatch }
            if warming.boolValue || (profile.model != nil && !ready.boolValue) {
                return RuntimeObservation(health: .starting, message: "MLX-VLM is loading the model.")
            }
            if ready.boolValue {
                guard let path = health["loaded_model"] as? String, !path.isEmpty else { throw RuntimeClientFailure.protocolMismatch }
                loaded = [path]
            }
        }
        let models = try compatibleModels(try await request(profile, path: "v1/models"))
        if let expected = profile.model {
            let reported = vision ? loaded : models
            // Python Path.resolve() preserves /private/var, Foundation may shorten it to /var.
            // Resolve only the caller's local path, never a server-provided string.
            var matches = reported.contains(expected)
            if !matches, profile.isLocal, expected.hasPrefix("/"), !expected.utf8.contains(0),
               let resolved = realpath(expected, nil) {
                defer { free(resolved) }
                matches = reported.contains(String(cString: resolved)) || reported.contains((expected as NSString).resolvingSymlinksInPath)
            }
            guard matches else {
                return RuntimeObservation(health: .incompatible, message: "MLX isn’t reporting the requested model. Check the server and port.")
            }
        }
        return RuntimeObservation(health: .ready, models: models, loaded: loaded)
    }

    func observe(_ profile: RuntimeProfile) async -> RuntimeObservation {
        do {
            try Task.checkCancellation()
            switch profile.engine {
            case .basalt:
                // Basalt publishes its current model separately from the cache listing.
                let snapshot = try await basaltSnapshot(profile)
                return RuntimeObservation(health: snapshot.ready ? .ready : .starting,
                                          models: snapshot.models, loaded: snapshot.loaded,
                                          message: snapshot.ready ? nil : "Basalt reports that its current model is not ready. Wait for loading to finish and refresh.")
            case .strata:
                do {
                    return try strataObservation(try await request(profile, path: "v1/telemetry"))
                } catch is RuntimeHTTPNotFound {
                    let models = try compatibleModels(try await request(profile, path: "v1/models"))
                    return RuntimeObservation(health: .ready, models: models,
                                              message: "This Strata version has no telemetry endpoint. Its compatibility model listing is monitor-only and does not establish loaded state.")
                }
            case .lmStudio, .llmster:
                let snapshot = try await nativeSnapshot(profile)
                return RuntimeObservation(health: .ready, models: snapshot.models, loaded: snapshot.loaded,
                                          message: "Loaded entries are native instance IDs; use an instance ID, not a model key, to unload.")
            case .ollama:
                let current = try await request(profile, path: "api/ps")
                let catalog = try await request(profile, path: "api/tags")
                guard let running = NativeStatus.ollamaModels(current), let cached = NativeStatus.ollamaModels(catalog) else {
                    throw RuntimeClientFailure.protocolMismatch
                }
                let sizes = running.compactMap(NativeStatus.ollamaBytes)
                var total: UInt64 = 0
                for size in sizes {
                    let (sum, overflow) = total.addingReportingOverflow(size)
                    guard !overflow else { throw RuntimeClientFailure.protocolMismatch }
                    total = sum
                }
                return RuntimeObservation(health: .ready, models: cached.compactMap { $0["name"] as? String },
                                          loaded: running.compactMap { $0["name"] as? String },
                                          memoryBytes: sizes.count == running.count ? total : nil)
            case .splash, .splish:
                guard let status = NativeStatus.splash(try await request(profile, path: "status")) else {
                    throw RuntimeClientFailure.protocolMismatch
                }
                return status
            case .mlx:
                return try await mlxObservation(profile)
            default:
                let object = try await request(profile, path: "v1/models")
                let models = try compatibleModels(object)
                return RuntimeObservation(health: .ready, models: models,
                                          message: "The compatibility API advertises models but does not establish which are loaded. Model changes are read-only here.")
            }
        } catch {
            let failure = Self.failure(error)
            return RuntimeObservation(health: failure.health, message: failure.message)
        }
    }

    /// Accept only the per-launch alias and the private server's literal loopback origin.
    func qualityRequest(_ profile: RuntimeProfile, countOnly: Bool, body: [String: Any]) async throws -> [String: Any] {
        let llama = profile.engine == .llamaCPP
        guard (llama || profile.engine == .splash), profile.endpoint.absoluteString == "http://127.0.0.1:\(profile.port)",
              body["model"] as? String == (llama ? profile.id : "local/" + profile.id) else {
            throw RuntimeError("Invalid private quality server.")
        }
        do {
            let counter = llama ? "input_tokens" : "count_tokens"
            let path = countOnly ? "v1/chat/completions/" + counter : "v1/chat/completions"
            // Large prefill can exceed two minutes before nonstreaming chat
            // returns any bytes. Do not extend status, counting or mutation calls.
            let longPrefill = !countOnly && (profile.context ?? 0) >= 65_536
            return try await request(profile, path: path, body: body, postTimeout: longPrefill ? 300 : 120)
        } catch {
            try Task.checkCancellation()
            throw RuntimeError(Self.failure(error).message)
        }
    }

    func benchmarkCounters(_ profile: RuntimeProfile, model: String) async throws -> BenchmarkRecord.SplashCounters {
        guard profile.engine == .splash, profile.isLocal else { throw RuntimeClientFailure.protocolMismatch }
        let object = try await request(profile, path: "status")
        guard NativeStatus.splash(object)?.loaded == [model] else {
            throw RuntimeError("Splash stopped serving the benchmark model.")
        }
        func bytes(_ section: String, _ field: String) -> UInt64? {
            NativeStatus.bytes((object[section] as? [String: Any])?[field])
        }
        let elapsed = (object["metrics"] as? [String: Any])?["decode_wall_ms"] as? NSNumber
        let ms = elapsed.flatMap { n -> Double? in
            guard CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite, n.doubleValue >= 0 else { return nil }
            return n.doubleValue
        }
        return .init(currentBytes: bytes("memory_actual", "current_bytes"), peakBytes: bytes("memory_actual", "peak_bytes"),
                     expertCapBytes: bytes("streamed_experts", "cap_bytes"), weightsReadBytes: bytes("disk", "weights_read_bytes"),
                     reusedTokens: bytes("cache", "reused_tokens"), decodeTokens: bytes("metrics", "decode_output_tokens"), decodeMS: ms)
    }

    func ollamaVersion(_ profile: RuntimeProfile) async -> String? {
        guard profile.engine == .ollama,
              let value = try? await request(profile, path: "api/version")["version"] as? String,
              value.range(of: #"^[0-9][0-9A-Za-z.+-]{0,63}$"#, options: .regularExpression) != nil else { return nil }
        return value
    }

    func llamaBuild(_ profile: RuntimeProfile) async -> String? {
        guard profile.engine == .llamaCPP,
              let value = try? await request(profile, path: "props")["build_info"] as? String,
              value.range(of: #"^[a-zA-Z0-9][a-zA-Z0-9.()+ _-]{0,95}$"#, options: .regularExpression) != nil else { return nil }
        return value
    }

    func load(_ model: String, on profile: RuntimeProfile) async throws {
        do {
            try Task.checkCancellation()
            try Self.validateIdentifier(model)
            try Self.requireLocalMutation(profile)
            switch profile.engine {
            case .basalt:
                guard profile.context == nil else {
                    throw RuntimeClientFailure(health: .incompatible, message: "Basalt hot-swap cannot set a context length. Configure context on the server and remove the profile override.")
                }
                try Self.validateRepoID(model)
                let snapshot = try await basaltSnapshot(profile)
                guard snapshot.models.contains(model) else { throw Self.notCached }
                let result = try await request(profile, path: "v1/models/load", body: ["model": model])
                guard result["status"] as? String == "loaded",
                      try basaltModelID(result) == model else { throw RuntimeClientFailure.protocolMismatch }
            case .lmStudio, .llmster:
                var body: [String: Any] = ["model": model]
                if let context = profile.context {
                    guard context > 0, context <= Int(Int32.max) else {
                        throw RuntimeClientFailure(health: .incompatible, message: "Use a positive context length no larger than 2147483647 tokens.")
                    }
                    body["context_length"] = context
                }
                let snapshot = try await nativeSnapshot(profile)
                guard snapshot.models.contains(model) else { throw Self.notCached }
                let result = try await request(profile, path: "api/v1/models/load", body: body)
                guard result["status"] as? String == "loaded",
                      let instance = result["instance_id"] as? String,
                      let type = result["type"] as? String,
                      ["llm", "embedding", "decision"].contains(type) else {
                    throw RuntimeClientFailure.protocolMismatch
                }
                try Self.validateIdentifier(instance)
            default:
                throw Self.readOnly
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw RuntimeError(Self.failure(error).message)
        }
    }

    func unload(_ instance: String, on profile: RuntimeProfile) async throws {
        do {
            try Task.checkCancellation()
            try Self.validateIdentifier(instance)
            try Self.requireLocalMutation(profile)
            guard profile.engine == .lmStudio || profile.engine == .llmster else {
                throw RuntimeClientFailure(health: .incompatible, message: "Unload is supported only by the native LM Studio/llmster API. Basalt and compatibility APIs have no supported unload operation here.")
            }
            let snapshot = try await nativeSnapshot(profile)
            guard snapshot.loaded.contains(instance) else {
                throw RuntimeClientFailure(health: .unavailable, message: "That instance is not currently loaded. Refresh and use an exact native loaded-instance ID, not its model key.")
            }
            let result = try await request(profile, path: "api/v1/models/unload", body: ["instance_id": instance])
            guard result["instance_id"] as? String == instance else { throw RuntimeClientFailure.protocolMismatch }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw RuntimeError(Self.failure(error).message)
        }
    }

    private static let notCached = RuntimeClientFailure(health: .unavailable, message: "The model is not in this server's native cached-model listing. Refresh and select a cached model; this action never downloads models.")
    private static let readOnly = RuntimeClientFailure(health: .incompatible, message: "Model changes are not supported for this runtime. Its compatibility API is read-only here; use the runtime's own controls.")

    private struct Snapshot {
        let models: [String]
        let loaded: [String]
        var ready = true
    }

    private func nativeSnapshot(_ profile: RuntimeProfile) async throws -> Snapshot {
        let object = try await request(profile, path: "api/v1/models")
        guard let entries = object["models"] as? [[String: Any]] else { throw RuntimeClientFailure.protocolMismatch }
        var keys: [String] = []
        var instances: [String] = []
        var seenKeys = Set<String>()
        var seenInstances = Set<String>()
        for entry in entries {
            guard let key = entry["key"] as? String,
                  let type = entry["type"] as? String,
                  ["llm", "embedding", "decision"].contains(type),
                  let loaded = entry["loaded_instances"] as? [[String: Any]],
                  seenKeys.insert(key).inserted else { throw RuntimeClientFailure.protocolMismatch }
            try Self.validateIdentifier(key)
            keys.append(key)
            for item in loaded {
                guard let id = item["id"] as? String, seenInstances.insert(id).inserted else {
                    throw RuntimeClientFailure.protocolMismatch
                }
                try Self.validateIdentifier(id)
                instances.append(id)
            }
        }
        return Snapshot(models: keys.sorted(), loaded: instances.sorted())
    }

    private func basaltSnapshot(_ profile: RuntimeProfile) async throws -> Snapshot {
        let object = try await request(profile, path: "v1/models")
        guard object["object"] as? String == "list",
              let entries = object["data"] as? [[String: Any]] else { throw RuntimeClientFailure.protocolMismatch }
        var models = Set<String>()
        for entry in entries { models.insert(try basaltModelID(entry)) }
        let current = try await request(profile, path: "v1/models/current")
        let id = try basaltModelID(current)
        // JSON booleans must not be confused with NSNumber numeric values.
        struct Readiness: Decodable { let is_ready: Bool; let status: String }
        let readiness = try JSONDecoder().decode(Readiness.self, from: JSONSerialization.data(withJSONObject: current))
        guard !readiness.status.isEmpty else { throw RuntimeClientFailure.protocolMismatch }
        return Snapshot(models: models.sorted(), loaded: readiness.is_ready ? [id] : [], ready: readiness.is_ready)
    }

    private func basaltModelID(_ entry: [String: Any]) throws -> String {
        guard entry["owned_by"] as? String == "basalt", entry["object"] as? String == "model",
              let advertisedID = entry["id"] as? String else { throw RuntimeClientFailure.protocolMismatch }
        try Self.validateIdentifier(advertisedID)
        // The vendor's display_name is the original repo ID. Never heuristically
        // turn a claude-local alias (which may contain ambiguous '--') into a repo.
        let canonical = entry["display_name"] as? String ?? advertisedID
        guard !canonical.hasPrefix("claude-local/") else { throw RuntimeClientFailure.protocolMismatch }
        try Self.validateRepoID(canonical)
        return canonical
    }

    private func strataObservation(_ object: [String: Any]) throws -> RuntimeObservation {
        guard let version = object["schema_version"] as? NSNumber,
              String(cString: version.objCType) != "c", version.doubleValue == 1 else {
            throw RuntimeClientFailure.protocolMismatch
        }
        let model = object["model"] as? [String: Any] ?? [:]
        let instance = object["instance"] as? [String: Any] ?? [:]
        var ids: [String] = []
        if let id = model["id"] as? String, id != "--" {
            try Self.validateIdentifier(id)
            ids = [id]
        }
        // null, "--", absent values, and numeric 0/1 are not a Boolean.
        // Decode only the field in use rather than copying all telemetry.
        struct LoadedFlag: Decodable { let loaded: Bool? }
        let flagData = try JSONSerialization.data(withJSONObject: ["loaded": model["loaded"] ?? NSNull()])
        let loaded = (try? JSONDecoder().decode(LoadedFlag.self, from: flagData))?.loaded
        let state = instance["state"] as? String
        let health: RuntimeHealth = state == "ready" ? .ready : .unavailable
        let message: String?
        if state == "draining" {
            message = "Strata is draining requests. Its reported resident model may remain loaded until draining finishes."
        } else if state != "ready" {
            message = "Strata's instance readiness is unavailable. Refresh or check the runtime's own status."
        } else if loaded == nil || (loaded == true && ids.isEmpty) {
            message = "Strata model residency or its model identifier is unavailable; no loaded model is inferred."
        } else {
            message = nil
        }
        // ram.used/total and devices[].memory are host/device scope, not this
        // model's resident allocation. Neither is used as memoryBytes.
        return RuntimeObservation(health: health, models: ids,
                                  loaded: loaded == true ? ids : [], message: message)
    }

    private func compatibleModels(_ object: [String: Any]) throws -> [String] {
        guard object["object"] as? String == "list",
              let entries = object["data"] as? [[String: Any]] else { throw RuntimeClientFailure.protocolMismatch }
        var ids = Set<String>()
        for entry in entries {
            guard let id = entry["id"] as? String else { throw RuntimeClientFailure.protocolMismatch }
            // MLX-LM advertises full local paths, and compatible servers may use
            // spaces or Unicode. These are display-only, never mutation targets.
            guard !id.trimmingCharacters(in: .whitespaces).isEmpty, id.utf8.count <= 4096,
                  id.rangeOfCharacter(from: .controlCharacters) == nil else { throw RuntimeClientFailure.protocolMismatch }
            ids.insert(id)
        }
        return ids.sorted()
    }

    private static func requireLocalMutation(_ profile: RuntimeProfile) throws {
        // Validate the entire URL before considering its host local. In particular
        // userinfo, queries and fragments are never used as credential sources.
        _ = try endpoint(profile.endpoint, path: "")
        guard profile.isLocal else {
            throw RuntimeClientFailure(health: .incompatible, message: "Remote endpoints are read-only. Configure a loopback server root to load or unload a model.")
        }
    }

    private static func validateIdentifier(_ id: String) throws {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.:/@+")
        guard !id.isEmpty, id.utf8.count <= 512,
              let first = id.utf8.first,
              (48...57).contains(first) || (65...90).contains(first) || (97...122).contains(first),
              id.unicodeScalars.allSatisfy({ allowed.contains($0) }),
              !id.contains(".."), !id.contains("//"), !id.hasSuffix("/") else {
            throw RuntimeClientFailure(health: .incompatible, message: "Use a model or instance ID from the server listing (1–512 ASCII letters, digits or -_.:/@+); filesystem paths, whitespace and traversal are not accepted.")
        }
    }

    private static func validateRepoID(_ id: String) throws {
        try validateIdentifier(id)
        let parts = id.split(separator: "/", omittingEmptySubsequences: false)
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        guard !id.hasPrefix("claude-local/"), parts.count == 2, parts.allSatisfy({ part in
            guard let first = part.utf8.first,
                  (48...57).contains(first) || (65...90).contains(first) || (97...122).contains(first) else { return false }
            return part.utf8.count <= 96 && part.unicodeScalars.allSatisfy { allowed.contains($0) }
        }) else {
            throw RuntimeClientFailure(health: .incompatible, message: "Basalt hot-swap requires the exact cached Hugging Face org/model ID, not a path or a claude-local alias.")
        }
    }

    private static func endpoint(_ root: URL, path: String) throws -> URL {
        guard var components = URLComponents(url: root, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.port.map({ (1...65535).contains($0) }) ?? true else {
            throw RuntimeClientFailure(health: .incompatible, message: "Configure an explicit http:// or https:// server root without credentials, query parameters or a fragment.")
        }
        let encoded = components.percentEncodedPath.lowercased()
        guard !encoded.contains("%2f"), !encoded.contains("%5c"),
              !components.path.contains("\\"),
              !components.path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !components.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
            throw RuntimeClientFailure(health: .incompatible, message: "Use a server root with a plain path prefix, without encoded separators or traversal components.")
        }
        var prefix = components.path
        while prefix.hasSuffix("/") { prefix.removeLast() }
        if prefix.hasSuffix("/v1") { prefix.removeLast(3) }
        components.scheme = scheme
        components.path = prefix + (path.isEmpty ? "" : "/" + path)
        guard let url = components.url else { throw RuntimeClientFailure.protocolMismatch }
        return url
    }

    private func request(_ profile: RuntimeProfile, path: String, body: [String: Any]? = nil,
                         postTimeout: TimeInterval = 120) async throws -> [String: Any] {
        try Task.checkCancellation()
        let url = try Self.endpoint(profile.endpoint, path: path)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: body == nil ? 8 : postTimeout)
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let result = try await transport.send(request, maximumResponseBytes: Self.maximumResponseBytes)
        try Task.checkCancellation()
        guard result.data.count <= Self.maximumResponseBytes else { throw RuntimeClientFailure.tooLarge }
        guard result.response.url == url else {
            throw RuntimeClientFailure(health: .incompatible, message: "The server changed the request destination. Configure the final server root explicitly; redirects are not followed.")
        }
        switch result.response.statusCode {
        case 200...299: break
        case 300...399:
            throw RuntimeClientFailure(health: .incompatible, message: "The server requested a redirect. Configure the final server root explicitly; redirects are not followed.")
        case 401, 403:
            throw RuntimeClientFailure(health: .unauthorized, message: "The server requires authorization or denied access. This client does not read or send stored credentials; use the runtime's own controls or configure an appropriate local endpoint.")
        case 404:
            throw RuntimeHTTPNotFound()
        case 405:
            throw RuntimeClientFailure.protocolMismatch
        case 408, 429, 500...599:
            throw RuntimeClientFailure(health: .unavailable, message: "The runtime is busy or unavailable. Check its status and retry manually; model changes are never retried automatically.")
        default:
            throw RuntimeClientFailure(health: .failed, message: "The runtime rejected the request. Check the runtime's local logs and refresh before retrying.")
        }
        let contentType = result.response.value(forHTTPHeaderField: "Content-Type")?
            .split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        guard contentType == "application/json" || (contentType.hasPrefix("application/") && contentType.hasSuffix("+json")),
              let object = try JSONSerialization.jsonObject(with: result.data) as? [String: Any],
              object["error"] == nil else { throw RuntimeClientFailure.protocolMismatch }
        return object
    }

    private static func failure(_ error: any Error) -> RuntimeClientFailure {
        if error is CancellationError || Task.isCancelled {
            return RuntimeClientFailure(health: .unavailable, message: "The runtime request was cancelled. Refresh when ready.")
        }
        if let failure = error as? RuntimeClientFailure { return failure }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled:
                return RuntimeClientFailure(health: .unavailable, message: "The runtime request was cancelled or an authentication challenge was refused. Stored credentials are never sent.")
            case .timedOut:
                return RuntimeClientFailure(health: .unavailable, message: "The runtime request timed out. Check the server and refresh; a timed-out model change may still be running on the server.")
            case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet, .networkConnectionLost:
                return RuntimeClientFailure(health: .offline, message: "Cannot reach the configured runtime. Check its server root and start it using its own controls.")
            default:
                return RuntimeClientFailure(health: .failed, message: "The connection could not be completed securely. Check the server address, certificate and network settings.")
            }
        }
        return .protocolMismatch
    }
}

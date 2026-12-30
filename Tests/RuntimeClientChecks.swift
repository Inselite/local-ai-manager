import Foundation

private struct RuntimeClientCheckFailure: Error {
    let message: String
}

private actor RuntimeClientFixtureTransport: RuntimeHTTPTransport {
    struct Reply: Sendable {
        let path: String
        var method = "GET"
        var json = "{}"
        var status = 200
        var contentType = "application/json"
        var responseURL: URL? = nil
        var bytes: Data? = nil
    }

    private var replies: [Reply]
    private var requests: [URLRequest] = []

    init(_ replies: [Reply]) { self.replies = replies }

    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> RuntimeHTTPResponse {
        requests.append(request)
        guard !replies.isEmpty else { throw RuntimeClientCheckFailure(message: "Unexpected HTTP request") }
        let reply = replies.removeFirst()
        guard request.url?.path == reply.path, request.httpMethod == reply.method else {
            throw RuntimeClientCheckFailure(message: "Unexpected HTTP path or method")
        }
        guard request.value(forHTTPHeaderField: "Authorization") == nil,
              request.value(forHTTPHeaderField: "Cookie") == nil,
              request.httpShouldHandleCookies == false,
              request.timeoutInterval > 0, request.timeoutInterval <= (reply.path == "/v1/chat/completions" ? 300 : 120),
              maximumResponseBytes == 2 * 1024 * 1024 else {
            throw RuntimeClientCheckFailure(message: "Unsafe HTTP request policy")
        }
        let response = HTTPURLResponse(url: reply.responseURL ?? request.url!, statusCode: reply.status,
                                       httpVersion: "HTTP/1.1", headerFields: ["Content-Type": reply.contentType])!
        return RuntimeHTTPResponse(data: reply.bytes ?? Data(reply.json.utf8), response: response)
    }

    func recorded() -> [URLRequest] { requests }
    func remaining() -> Int { replies.count }
}

private actor RuntimeClientCancellationTransport: RuntimeHTTPTransport {
    private var started = false
    private var waiter: CheckedContinuation<Void, Never>?

    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> RuntimeHTTPResponse {
        started = true
        waiter?.resume()
        waiter = nil
        try await Task.sleep(nanoseconds: 60_000_000_000)
        throw RuntimeClientCheckFailure(message: "Cancellation failed to interrupt request")
    }

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { waiter = $0 }
    }
}

struct RuntimeClientChecks {
    private static let native = #"{"models":[{"type":"llm","key":"org/cached","loaded_instances":[{"id":"instance-2","config":{}},{"id":"instance-1","config":{}}]},{"type":"embedding","key":"org/unloaded","loaded_instances":[]}]}"#
    private static let basaltList = #"{"object":"list","data":[{"id":"claude-local/org--model-with--dashes","object":"model","owned_by":"basalt","display_name":"org/model-with--dashes","is_loaded":true}]}"#
    private static let basaltCurrent = #"{"id":"claude-local/org--model-with--dashes","object":"model","owned_by":"basalt","display_name":"org/model-with--dashes","is_ready":true,"status":"ready","size_bytes":123456}"#

    static func run() async throws {
        try await compatibleListingsAreNotLoaded()
        try await nativeQualification()
        try await qualityRequests()
        try await mlxBackgroundPreload()
        try await strataTelemetryIsAuthoritative()
        try await nativeInstancesHaveDistinctIdentity()
        try await nativeMutationsUseExactIdentifiers()
        try await basaltUsesCanonicalCachedIDs()
        try await mutationsFailClosed()
        try await invalidEndpointsNeverSend()
        try await malformedResponsesFailClosed()
        try await cancellationIsPreserved()
    }

    private static func qualityRequests() async throws {
        let transport = RuntimeClientFixtureTransport([
            .init(path: "/v1/chat/completions/count_tokens", method: "POST", json: #"{"input_tokens":8192}"#),
            .init(path: "/v1/chat/completions", method: "POST", json: #"{"error":"private"}"#)
        ])
        let client = RuntimeClient(transport: transport)
        let request = ["model": "local/fixture"]
        try await expectFailure { _ = try await client.qualityRequest(profile(.splash, "https://example.invalid"), countOnly: false, body: request) }
        try await expectFailure { _ = try await client.qualityRequest(profile(.splash), countOnly: false, body: ["model": "other"]) }
        let count = try await client.qualityRequest(profile(.splash), countOnly: true, body: request)
        try require(count["input_tokens"] as? Int == 8192, "Wrong rendered prompt count")
        try await expectFailure { _ = try await client.qualityRequest(profile(.splash), countOnly: false, body: request) }
        try require(await transport.recorded().count == 2, "Unexpected quality request or retry")
        let llama = RuntimeClientFixtureTransport([
            .init(path: "/v1/chat/completions/input_tokens", method: "POST", json: #"{"input_tokens":32768}"#),
            .init(path: "/v1/chat/completions", method: "POST", json: #"{"model":"fixture"}"#),
            .init(path: "/v1/chat/completions", method: "POST", json: #"{"model":"fixture"}"#)
        ])
        let cpp = RuntimeClient(transport: llama)
        try await expectFailure { _ = try await cpp.qualityRequest(profile(.llamaCPP), countOnly: false, body: request) }
        try await expectFailure { _ = try await cpp.qualityRequest(profile(.ollama), countOnly: true, body: request) }
        var long = profile(.llamaCPP)
        long.context = 67_584
        let rendered = try await cpp.qualityRequest(long, countOnly: true, body: ["model": "fixture"])
        _ = try await cpp.qualityRequest(long, countOnly: false, body: ["model": "fixture"])
        let answer = try await cpp.qualityRequest(profile(.llamaCPP), countOnly: false, body: ["model": "fixture"])
        try require(rendered["input_tokens"] as? Int == 32768 && answer["model"] as? String == "fixture", "Wrong llama.cpp quality routing")
        let deadlines = await llama.recorded().map(\.timeoutInterval)
        try require(deadlines == [120, 300, 120], "Only long-context generation gets the extended deadline")
    }

    private static func profile(_ engine: RuntimeID, _ root: String = "http://127.0.0.1:8080", context: Int? = nil) -> RuntimeProfile {
        RuntimeProfile(id: "fixture", engine: engine, endpoint: URL(string: root)!, context: context)
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw RuntimeClientCheckFailure(message: message) }
    }

    private static func expectFailure(_ action: () async throws -> Void) async throws {
        do { try await action() }
        catch is RuntimeError { return }
        throw RuntimeClientCheckFailure(message: "Expected a safe RuntimeError")
    }

    private static func compatibleListingsAreNotLoaded() async throws {
        for engine in [RuntimeID.llamaCPP, .omlx, .ds4, .openAI, .vllmMLX] {
            let transport = RuntimeClientFixtureTransport([
                .init(path: "/proxy/v1/models", json: #"{"object":"list","data":[{"id":"org/z","is_loaded":true},{"id":"org/a"},{"id":"org/a"}]}"#)
            ])
            let result = await RuntimeClient(transport: transport).observe(profile(engine, "https://example.invalid/proxy/v1/"))
            try require(result.health == .ready && result.models == ["org/a", "org/z"], "Compatible model list or prefix normalization failed")
            try require(result.loaded.isEmpty && result.memoryBytes == nil, "Compatible model advertisements must not imply residency or memory")
            try require(await transport.remaining() == 0, "Configured endpoint was not observed")
        }
    }

    private static func mlxBackgroundPreload() async throws {
        let listing = #"{"object":"list","data":[{"id":"/models/one"}]}"#
        let fixture = RuntimeClientFixtureTransport([
            .init(path: "/health", json: #"{"status":"healthy","preload_in_progress":true,"model_ready":false}"#),
            .init(path: "/health", json: #"{"status":"healthy","model_ready":false,"preload_in_progress":false,"preload_failures":{"text_generation":{"error":"private path"}}}"#),
            .init(path: "/health", json: #"{"status":"healthy","model_ready":true,"preload_in_progress":false,"loaded_model":"/models/other"}"#),
            .init(path: "/v1/models", json: listing),
            .init(path: "/health", json: #"{"status":"healthy","model_ready":true,"preload_in_progress":false,"loaded_model":"/models/one"}"#),
            .init(path: "/v1/models", json: listing),
            .init(path: "/health", status: 404), .init(path: "/v1/models", json: listing),
            .init(path: "/health", json: #"{"status":"ok"}"#),
            .init(path: "/v1/models", json: #"{"object":"list","data":[{"id":"/private/var"}]}"#)
        ])
        let client = RuntimeClient(transport: fixture)
        var server = profile(.mlx)
        server.model = "/models/one"
        let starting = await client.observe(server)
        try require(starting.health == .starting && starting.loaded.isEmpty, "Preload reported ready before model startup")
        let failed = await client.observe(server)
        try require(failed.health == .failed && failed.message?.contains("private path") == false, "Failed preload was accepted or leaked server output")
        let mismatch = await client.observe(server)
        try require(mismatch.health == .incompatible, "Cached model masked a different loaded model")
        let ready = await client.observe(server)
        try require(ready.health == .ready && ready.loaded == ["/models/one"], "Ready vision model missed")
        let legacy = await client.observe(server)
        try require(legacy.health == .ready && legacy.loaded.isEmpty, "Older MLX-LM server rejected or miscounted")
        server.model = "/var"
        let canonical = await client.observe(server)
        try require(canonical.health == .ready, "MLX-LM uses /private/var for temporary paths under /var")
    }

    private static func nativeQualification() async throws {
        let fixture = RuntimeClientFixtureTransport([
            .init(path: "/api/ps", json: #"{"models":[{"name":"one","size_vram":0,"size":120}]}"#),
            .init(path: "/api/tags", json: #"{"models":[{"name":"one"},{"name":"two"}]}"#),
            .init(path: "/api/version", json: #"{"version":"0.40.21"}"#),
            .init(path: "/props", json: #"{"build_info":"b13368-7b923e60"}"#),
            .init(path: "/health", json: #"{"status":"ok"}"#),
            .init(path: "/v1/models", json: #"{"object":"list","data":[{"id":"/tmp/Local Models/tiny"}]}"#),
            .init(path: "/v1/models", json: #"{"object":"list","data":[{"id":"bad\nname"}]}"#),
            .init(path: "/status", json: #"{"ready":false,"instance":{"model":"A"}}"#),
            .init(path: "/status", json: #"{"ready":true,"instance":{"model":"A"},"memory_actual":{"current_bytes":128}}"#),
            .init(path: "/status", json: #"{"ready":true,"instance":{"model":"A"},"memory_actual":{"peak_bytes":1024},"streamed_experts":{"cap_bytes":512},"disk":{"weights_read_bytes":12000000000},"metrics":{"decode_output_tokens":10,"decode_wall_ms":52.5}}"#),
            .init(path: "/status", json: #"{"ready":1}"#),
            .init(path: "/api/ps", json: #"{"models":[]}"#),
            .init(path: "/api/tags", json: #"{"models":[]}"#),
            .init(path: "/api/ps", status: 503)
        ])
        let client = RuntimeClient(transport: fixture)
        let report = try await RuntimeQualification.measure(profile(.ollama), samples: 1, client: client)
        try require(report.serverVersion == "0.40.21" && report.modelCount == 2 && report.reportedLoadedCount == 1 && report.memoryBytes == 120, "Ollama cached and loaded models must remain distinct")
        try require(await client.llamaBuild(profile(.llamaCPP)) == "b13368-7b923e60", "Missing server build identity")
        let mlx = await client.observe(profile(.mlx))
        try require(mlx.models == ["/tmp/Local Models/tiny"] && mlx.loaded.isEmpty, "Local MLX paths are display IDs, not proof of residency")
        let invalid = await client.observe(profile(.openAI))
        try require(invalid.health == .incompatible, "Control characters must not reach the server menu")
        let warming = await client.observe(profile(.splash))
        try require(warming.health == .starting && warming.loaded.isEmpty, "Warming server was counted as loaded")
        let ready = await client.observe(profile(.splish))
        try require(ready.loaded == ["A"] && ready.memoryBytes == 128, "Splish resident allocation was lost")
        let counters = try await client.benchmarkCounters(profile(.splash), model: "A")
        try require(counters.peakBytes == 1024 && counters.currentBytes == nil && counters.weightsReadBytes == 12_000_000_000
                    && counters.expertCapBytes == 512 && counters.decodeMS == 52.5, "Splash counters were missing or invented")
        let malformed = await client.observe(profile(.splash))
        try require(malformed.health == .incompatible, "Numeric Splash readiness was accepted")
        let partial = try await RuntimeQualification.measure(profile(.ollama), samples: 5, client: client)
        try require(partial.successfulSamples == 1 && partial.health == .unavailable && partial.medianMS == partial.firstMS, "Unsuccessful requests polluted timings")
        try require(await fixture.remaining() == 0, "Unexpected native requests")
    }

    private static func strataTelemetryIsAuthoritative() async throws {
        let cases: [(String, [String], [String], RuntimeHealth)] = [
            (#"{"schema_version":1,"model":{"id":"org/model","loaded":true},"instance":{"state":"ready"},"ram":{"used":987654321},"devices":[{"memory_used":999999}]}"#, ["org/model"], ["org/model"], .ready),
            (#"{"schema_version":1,"model":{"id":"org/model","loaded":false},"instance":{"state":"ready"}}"#, ["org/model"], [], .ready),
            (#"{"schema_version":1,"model":{"id":"org/model","loaded":true},"instance":{"state":"draining"}}"#, ["org/model"], ["org/model"], .unavailable),
            (#"{"schema_version":1,"model":{"id":null,"loaded":null},"instance":{"state":null}}"#, [], [], .unavailable),
            (#"{"schema_version":1,"model":{"id":"--","loaded":"--"},"instance":{"state":"--"}}"#, [], [], .unavailable),
            (#"{"schema_version":1,"model":{"id":"org/model","loaded":1},"instance":{"state":"ready"}}"#, ["org/model"], [], .ready),
            (#"{"schema_version":1,"model":{"id":null,"loaded":true},"instance":{"state":"ready"}}"#, [], [], .ready),
            (#"{"schema_version":1,"model":{},"instance":{}}"#, [], [], .unavailable)
        ]
        for (json, models, loaded, health) in cases {
            let transport = RuntimeClientFixtureTransport([.init(path: "/tenant/v1/telemetry", json: json)])
            let result = await RuntimeClient(transport: transport).observe(profile(.strata, "http://localhost:8080/tenant/v1/"))
            try require(result.health == health && result.models == models && result.loaded == loaded, "Strata telemetry residency or instance state was misinterpreted")
            try require(result.memoryBytes == nil, "Host or GPU telemetry must not be reported as model memory")
            try require(await transport.recorded().count == 1, "Telemetry must not probe compatibility or legacy targets when it answers")
        }
        let fallback = RuntimeClientFixtureTransport([
            .init(path: "/v1/telemetry", status: 404),
            .init(path: "/v1/models", json: #"{"object":"list","data":[{"id":"org/model","is_loaded":true}]}"#)
        ])
        let compatible = await RuntimeClient(transport: fallback).observe(profile(.strata))
        try require(compatible.health == .ready && compatible.models == ["org/model"] && compatible.loaded.isEmpty, "Strata's 404 fallback must remain monitor-only")
        try require(await fallback.recorded().count == 2, "Strata 404 must use only the explicit compatibility fallback")
        for status in [401, 403, 405, 500] {
            let transport = RuntimeClientFixtureTransport([.init(path: "/v1/telemetry", status: status)])
            let result = await RuntimeClient(transport: transport).observe(profile(.strata))
            try require(result.health != .ready && result.loaded.isEmpty, "Strata HTTP failure must not imply residency")
            try require(await transport.recorded().count == 1, "Only telemetry 404 permits a fallback")
        }
        for json in [
            #"{"schema_version":2,"model":{"id":"org/model","loaded":true},"instance":{"state":"ready"}}"#,
            #"{"schema_version":true,"model":{"id":"org/model","loaded":true},"instance":{"state":"ready"}}"#,
            #"{"object":"list","data":[{"id":"org/model"}]}"#
        ] {
            let transport = RuntimeClientFixtureTransport([.init(path: "/v1/telemetry", json: json)])
            let result = await RuntimeClient(transport: transport).observe(profile(.strata))
            try require(result.health == .incompatible && result.loaded.isEmpty, "Unknown Strata telemetry schema must fail closed")
            try require(await transport.recorded().count == 1, "Schema mismatch must not probe fallback endpoints")
        }
    }

    private static func nativeInstancesHaveDistinctIdentity() async throws {
        for engine in [RuntimeID.lmStudio, .llmster] {
            let transport = RuntimeClientFixtureTransport([.init(path: "/tenant/api/v1/models", json: native)])
            let result = await RuntimeClient(transport: transport).observe(profile(engine, "http://localhost:1234/tenant/v1"))
            try require(result.health == .ready && result.models == ["org/cached", "org/unloaded"], "Native cached model keys were lost")
            try require(result.loaded == ["instance-1", "instance-2"], "Native instance IDs must remain separate from model keys")
            try require(result.memoryBytes == nil, "Cached file sizes are not resident memory")
        }
    }

    private static func nativeMutationsUseExactIdentifiers() async throws {
        let transport = RuntimeClientFixtureTransport([
            .init(path: "/prefix/api/v1/models", json: native),
            .init(path: "/prefix/api/v1/models/load", method: "POST", json: #"{"status":"loaded","type":"llm","instance_id":"another-instance"}"#),
            .init(path: "/prefix/api/v1/models", json: native),
            .init(path: "/prefix/api/v1/models/unload", method: "POST", json: #"{"instance_id":"instance-2"}"#)
        ])
        let client = RuntimeClient(transport: transport)
        let target = profile(.llmster, "http://[::1]:1234/prefix/v1/", context: 8192)
        try await client.load("org/cached", on: target)
        try await client.unload("instance-2", on: target)
        let requests = await transport.recorded()
        try require(requests.count == 4, "Native mutation must preflight once and never retry")
        let load = try JSONSerialization.jsonObject(with: requests[1].httpBody!) as! [String: Any]
        let unload = try JSONSerialization.jsonObject(with: requests[3].httpBody!) as! [String: Any]
        try require(load["model"] as? String == "org/cached" && load["context_length"] as? Int == 8192, "Native load payload changed")
        try require(unload["instance_id"] as? String == "instance-2" && unload["model"] == nil, "Unload must send exact native instance_id")
        try require(requests[1].value(forHTTPHeaderField: "Content-Type") == "application/json", "Mutation must use JSON")
    }

    private static func basaltUsesCanonicalCachedIDs() async throws {
        let transport = RuntimeClientFixtureTransport([
            .init(path: "/prefix/v1/models", json: basaltList),
            .init(path: "/prefix/v1/models/current", json: basaltCurrent),
            .init(path: "/prefix/v1/models", json: basaltList),
            .init(path: "/prefix/v1/models/current", json: basaltCurrent),
            .init(path: "/prefix/v1/models/load", method: "POST", json: #"{"id":"claude-local/org--model-with--dashes","object":"model","owned_by":"basalt","display_name":"org/model-with--dashes","status":"loaded"}"#)
        ])
        let client = RuntimeClient(transport: transport)
        let target = profile(.basalt, "http://localhost:8080/prefix/v1///")
        let result = await client.observe(target)
        try require(result.health == .ready && result.models == ["org/model-with--dashes"] && result.loaded == result.models, "Basalt canonical display_name was not preserved")
        try require(result.memoryBytes == nil, "Basalt cached weight bytes must not be reported as resident memory")
        try await client.load("org/model-with--dashes", on: target)
        let requests = await transport.recorded()
        let payload = try JSONSerialization.jsonObject(with: requests[4].httpBody!) as! [String: Any]
        try require(payload["model"] as? String == "org/model-with--dashes", "Basalt alias transformation corrupted a repo ID")
        try require(await transport.remaining() == 0, "Basalt used an unexpected route")

        let loading = basaltCurrent.replacingOccurrences(of: "\"is_ready\":true", with: "\"is_ready\":false")
        let warming = RuntimeClientFixtureTransport([.init(path: "/v1/models", json: basaltList), .init(path: "/v1/models/current", json: loading)])
        let pending = await RuntimeClient(transport: warming).observe(profile(.basalt))
        try require(pending.health == .starting && pending.loaded.isEmpty, "Basalt's fallback current ID must not appear loaded before readiness")
    }

    private static func mutationsFailClosed() async throws {
        let noRequests = RuntimeClientFixtureTransport([])
        let client = RuntimeClient(transport: noRequests)
        for root in ["http://example.invalid", "http://127.0.0.2", "http://localhost.example.invalid", "https://192.0.2.1"] {
            try await expectFailure { try await client.load("org/cached", on: profile(.lmStudio, root)) }
            try await expectFailure { try await client.unload("instance-1", on: profile(.lmStudio, root)) }
        }
        for id in ["", "../model", "/org/model", "~/model", "org/../model", "org/model\n", "org/model?x", "org/model%2fother", "org//model", String(repeating: "a", count: 513)] {
            try await expectFailure { try await client.load(id, on: profile(.lmStudio)) }
            try await expectFailure { try await client.unload(id, on: profile(.lmStudio)) }
        }
        try await expectFailure { try await client.load("org/cached", on: profile(.openAI)) }
        try await expectFailure { try await client.unload("org/cached", on: profile(.basalt)) }
        try await expectFailure { try await client.load("claude-local/org--model", on: profile(.basalt)) }
        try await expectFailure { try await client.load("org/cached", on: profile(.basalt, context: 4096)) }
        try await expectFailure { try await client.load("org/cached", on: profile(.lmStudio, context: 0)) }
        try require(await noRequests.recorded().isEmpty, "Rejected input must not send requests")

        let wrongInstance = RuntimeClientFixtureTransport([.init(path: "/api/v1/models", json: native)])
        try await expectFailure { try await RuntimeClient(transport: wrongInstance).unload("org/cached", on: profile(.lmStudio)) }
        try require(await wrongInstance.recorded().count == 1, "A model key must not be substituted for an unload instance")
        let uncached = RuntimeClientFixtureTransport([.init(path: "/api/v1/models", json: native)])
        try await expectFailure { try await RuntimeClient(transport: uncached).load("org/not-cached", on: profile(.lmStudio)) }
        try require(await uncached.recorded().count == 1, "Uncached model must not trigger load/download")
        let wrongProtocol = RuntimeClientFixtureTransport([.init(path: "/api/v1/models", json: #"{"object":"list","data":[{"id":"org/cached"}]}"#)])
        try await expectFailure { try await RuntimeClient(transport: wrongProtocol).load("org/cached", on: profile(.lmStudio)) }
        try require(await wrongProtocol.recorded().count == 1, "Wrong protocol must not cause a mutation or a fallback probe")
    }

    private static func invalidEndpointsNeverSend() async throws {
        let transport = RuntimeClientFixtureTransport([])
        let client = RuntimeClient(transport: transport)
        for root in ["file:///tmp/server", "ftp://localhost/server", "http://user:secret@localhost", "http://localhost?token=secret", "http://localhost/#secret", "http://localhost/a/%2e%2e/b", "http://localhost/a%2fb"] {
            let target = profile(.lmStudio, root)
            let result = await client.observe(target)
            try require(result.health == .incompatible, "Invalid endpoint was accepted")
            try require(!(result.message ?? "").contains("secret"), "Endpoint credentials leaked into a message")
            try await expectFailure { try await client.load("org/cached", on: target) }
        }
        try require(await transport.recorded().isEmpty, "Invalid endpoint caused network traffic")
    }

    private static func malformedResponsesFailClosed() async throws {
        let malformed = [
            #"{"models":[{"type":"llm","key":"org/cached"}]}"#,
            #"{"models":[{"type":"llm","key":"org/cached","loaded_instances":[{"id":"same"},{"id":"same"}]}]}"#,
            #"{"models":[{"type":"llm","key":"org/a","loaded_instances":[]},{"type":"llm","key":"org/a","loaded_instances":[]}]}"#,
            #"{"models":[{"type":"unknown","key":"org/a","loaded_instances":[]}]}"#,
            #"{"models":[{"type":"llm","key":"../private/path","loaded_instances":[]}]}"#,
            #"{"error":"secret filesystem path /Users/private"}"#,
            "<html>not an API</html>"
        ]
        for json in malformed {
            let transport = RuntimeClientFixtureTransport([.init(path: "/api/v1/models", json: json)])
            let result = await RuntimeClient(transport: transport).observe(profile(.lmStudio))
            try require(result.health == .incompatible && result.loaded.isEmpty, "Malformed native protocol was accepted")
            try require(!(result.message ?? "").contains("/Users/private"), "Server error body leaked")
        }
        for status in [302, 401, 403, 404, 429, 503] {
            let transport = RuntimeClientFixtureTransport([.init(path: "/v1/models", json: "sensitive server output", status: status)])
            let result = await RuntimeClient(transport: transport).observe(profile(.openAI))
            let expected: RuntimeHealth = [401, 403].contains(status) ? .unauthorized : ([429, 503].contains(status) ? .unavailable : .incompatible)
            try require(result.health == expected && result.models.isEmpty, "HTTP status mapped incorrectly")
            try require(!(result.message ?? "").contains("sensitive"), "HTTP error payload leaked")
            try require(await transport.recorded().count == 1, "Error triggered an unauthorized fallback request")
        }
        let redirect = RuntimeClientFixtureTransport([.init(path: "/v1/models", json: #"{"object":"list","data":[]}"#, responseURL: URL(string: "http://other.invalid/v1/models"))])
        let redirected = await RuntimeClient(transport: redirect).observe(profile(.openAI))
        try require(redirected.health == .incompatible, "Changed response destination was accepted")
        let large = RuntimeClientFixtureTransport([.init(path: "/v1/models", bytes: Data(repeating: 32, count: 2 * 1024 * 1024 + 1))])
        let overflow = await RuntimeClient(transport: large).observe(profile(.openAI))
        try require(overflow.health == .incompatible && (overflow.message ?? "").contains("2 MiB"), "Oversized body was not bounded")
        let html = RuntimeClientFixtureTransport([.init(path: "/v1/models", json: #"{"object":"list","data":[]}"#, contentType: "text/html")])
        let wrongType = await RuntimeClient(transport: html).observe(profile(.openAI))
        try require(wrongType.health == .incompatible, "Non-JSON content type was accepted")

        let numericReady = basaltCurrent.replacingOccurrences(of: "\"is_ready\":true", with: "\"is_ready\":1")
        let basalt = RuntimeClientFixtureTransport([.init(path: "/v1/models", json: basaltList), .init(path: "/v1/models/current", json: numericReady)])
        let wrongReadiness = await RuntimeClient(transport: basalt).observe(profile(.basalt))
        try require(wrongReadiness.health == .incompatible && wrongReadiness.loaded.isEmpty, "Numeric readiness must not imply loaded state")
    }

    private static func cancellationIsPreserved() async throws {
        let transport = RuntimeClientCancellationTransport()
        let client = RuntimeClient(transport: transport)
        let task = Task { try await client.load("org/cached", on: profile(.lmStudio)) }
        await transport.waitUntilStarted()
        task.cancel()
        do { try await task.value }
        catch is CancellationError { return }
        throw RuntimeClientCheckFailure(message: "Cancellation must remain CancellationError, not RuntimeError")
    }
}

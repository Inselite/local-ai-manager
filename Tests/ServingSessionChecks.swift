import Foundation

enum ServingSessionChecks {
    private actor Response {
        var code = 0
        var data = Data()
        func record(_ status: Int, _ payload: Data) { code = status; data = payload }
        func result() throws -> (Int, [String: Any]) {
            (code, try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:])
        }
    }

    static func run(home: String) async throws {
        let digest = String(repeating: "a", count: 64)
        let pinned = try ServingSelection(workload: "coding", options: ["--engine": "splash", "--model-sha256": digest])
        let saver = try pinned.selecting("memory-saver")
        precondition(saver.request.priority == .memory && saver.request.engine == .splash && saver.request.modelSHA256 == digest)
        let retrieval = try saver.replacing(["workload": "retrieval", "context": 65536, "engine": "auto", "model_sha256": "auto"])
        precondition(retrieval.request.tasks == ["retrieval65536"] && retrieval.request.engine == nil && retrieval.request.modelSHA256 == nil)
        let back = try retrieval.replacing(["workload": "coding"])
        precondition(back.request.context != retrieval.request.context && back.request.tasks == ["swift", "python"])

        let directory = URL(fileURLWithPath: home).appendingPathComponent("session-checks")
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = BenchmarkHistory(directory: directory)
        let session = ServingSession(selection: pinned, idle: .seconds(1), history: history)
        func call(_ path: String, _ json: String? = nil) async throws -> (Int, [String: Any]) {
            let response = Response()
            try await session.handle(json == nil ? "GET" : "POST", path, Data((json ?? "").utf8)) { code, _, bytes in
                await response.record(code, bytes)
            }
            return try await response.result()
        }
        for body in [#"{"context":true}"#, #"{"workload":"retrieval","context":4096}"#,
                     #"{"engine":"strata"}"#, #"{"model_sha256":"prefix"}"#, #"{"executable":"/bin/sh"}"#] {
            let response = try await call("/v1/session", body)
            precondition(response.0 == 400)
        }
        let path = try await call("/v1/chat/completions", #"{"model":"/tmp/file.gguf","messages":[{"role":"user","content":"hello"}]}"#)
        precondition(path.0 == 400)
        let unavailable = try await call("/v1/session", #"{"preset":"memory-saver"}"#)
        let state = try await call("/health")
        precondition(unavailable.0 == 503 && state.1["loaded"] as? Bool == false && state.1["preset"] as? String == "performance")
        // Failure must release the inference lease. A separate benchmark can immediately acquire it.
        let lease = try history.claim()
        try lease.close()

        // Hold a reply open, not a real model, and exercise actor reentrancy during the suspended write.
        let (started, signal) = AsyncStream<Void>.makeStream()
        let operation = Task {
            try await session.handle("POST", "/v1/unload", Data("{}".utf8)) { status, _, _ in
                if status == 200 {
                    signal.yield(())
                    try await Task.sleep(for: .seconds(5))
                    preconditionFailure("Session cancellation did not reach the operation")
                }
            }
        }
        var iterator = started.makeAsyncIterator()
        _ = await iterator.next()
        signal.finish()
        let conflict = try await call("/v1/session", "{}")
        let cancel = try await call("/v1/cancel", "{}")
        try await operation.value
        let idle = try await call("/health")
        precondition(conflict.0 == 409 && cancel.0 == 202 && idle.1["busy"] as? Bool == false)
        print("PASS: serving presets, engine and digest pins, empty history, lease release, contention and cancellation")
    }
}

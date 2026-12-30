import Darwin
import Foundation

@MainActor enum LocalAPIChecks {
    private actor ReplyCode {
        private(set) var value = 0
        func record(_ code: Int) { value = code }
    }

    private final class LoopbackSocket {
        let descriptor: Int32
        let port: Int

        init(listening: Bool, port: Int = 0) throws {
            let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard descriptor >= 0 else { throw RuntimeError("Cannot create a loopback test socket.") }
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = UInt16(port).bigEndian
            address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    listening ? Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                              : Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard result == 0 else { Darwin.close(descriptor); throw RuntimeError("Cannot bind or connect a loopback test socket.") }
            if listening, Darwin.listen(descriptor, 4) != 0 {
                Darwin.close(descriptor)
                throw RuntimeError("Cannot listen on a loopback test socket.")
            }
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let located = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getsockname(descriptor, $0, &size) }
            }
            guard located == 0 else { Darwin.close(descriptor); throw RuntimeError("Cannot read the loopback test port.") }
            self.descriptor = descriptor
            self.port = listening ? Int(UInt16(bigEndian: address.sin_port)) : port
        }

        deinit { Darwin.close(descriptor) }

        func sendPartialHeader() throws {
            let data = Data("GET /health HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n".utf8)
            let count = data.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress, $0.count, 0) }
            guard count == data.count else { throw RuntimeError("Cannot send the partial loopback request.") }
        }
    }

    private static func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw RuntimeError("The local API did not finish its lifecycle transition.") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    static func run(home: String) async throws {
        let directory = URL(fileURLWithPath: home).appendingPathComponent("local-api-checks")
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = BenchmarkHistory(directory: directory)
        let selection = try ServingSelection(workload: "coding", options: [:])
        let api = LocalAPIController(history: history)
        defer { api.stop() }

        var occupied: LoopbackSocket? = try LoopbackSocket(listening: true)
        let port = occupied!.port
        var falselyListened = false
        api.changed = { if api.phase == .listening { falselyListened = true } }
        try api.start(port: port, selection: selection)
        try await wait { api.phase == .stopped }
        precondition(api.error != nil && !falselyListened && !api.busy && api.model == nil)
        api.changed = nil
        occupied = nil

        // Cancel an automatic warm before listener readiness: it must stay a lazy, usable API.
        try api.load(selection)
        api.cancelRequest()
        try await wait { api.phase == .listening }
        precondition(api.port == port && !api.busy && api.error == nil && api.model == nil)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 2
        let client = URLSession(configuration: configuration)
        defer { client.invalidateAndCancel() }
        func call(_ path: String, post: Bool = false) async throws -> (Int, [String: Any]) {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
            if post {
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = Data("{}".utf8)
            }
            let (bytes, response) = try await client.data(for: request)
            return ((response as! HTTPURLResponse).statusCode,
                    try JSONSerialization.jsonObject(with: bytes) as! [String: Any])
        }
        let health = try await call("/health")
        precondition(health.0 == 200 && health.1["loaded"] as? Bool == false && health.1["busy"] as? Bool == false)
        let cancel = try await call("/v1/cancel", post: true)
        precondition(cancel.0 == 202)
        do { try api.unload(token: UUID()); preconditionFailure("An unowned model token was accepted") }
        catch is RuntimeError {}
        let lease = try history.claim()
        try lease.close()

        // An incomplete real client must not hold shutdown open until the HTTP input timeout.
        let partial = try LoopbackSocket(listening: false, port: port)
        try partial.sendPartialHeader()
        api.stop()
        precondition(api.phase == .stopping)
        try await wait { api.phase == .stopped }
        withExtendedLifetime(partial) {}
        precondition(api.model == nil && !api.busy)

        // Repeated stop-before-ready cycles must not publish readiness into a newer launch.
        for _ in 0..<3 {
            try api.start(port: port, selection: selection)
            api.stop()
            try await wait { api.phase == .stopped }
        }
        try api.start(port: port, selection: selection)
        try await wait { api.phase == .listening }
        let recovered = try await call("/health")
        precondition(recovered.0 == 200 && api.error == nil && api.model == nil)
        // A request failure is not a listener failure. Keep serving health,
        // but don't leave that session's warning on the Off row after Stop.
        let noEvidence = try await call("/v1/session", post: true)
        precondition(noEvidence.0 == 503)
        try await wait { !api.busy && api.error != nil }
        let stillListening = try await call("/health")
        precondition(api.phase == .listening && stillListening.0 == 200)
        api.stop()
        try await wait { api.phase == .stopped }
        precondition(api.error == nil && api.model == nil && !api.busy)

        // Cancellation reaches a suspended foreground session operation without loading a model.
        let session = ServingSession(selection: selection, idle: .seconds(300), history: history)
        let (started, signal) = AsyncStream<Void>.makeStream()
        let reply = ReplyCode()
        let request = Task {
            try await session.handle("POST", "/v1/unload", Data("{}".utf8)) { code, _, _ in
                await reply.record(code)
                signal.yield(())
                if code == 200 {
                    try await Task.sleep(for: .seconds(2))
                    throw RuntimeError("The no-model operation was not cancelled.")
                }
            }
        }
        var iterator = started.makeAsyncIterator()
        _ = await iterator.next()
        signal.finish()
        await session.cancelRequest()
        try await request.value
        let code = await reply.value
        precondition(code == 409)
        let state = await session.snapshot()
        precondition(!state.busy && state.model == nil)
        await session.shutdown()
        print("PASS: desktop API occupied port, lazy readiness, cancellation, owned teardown and recovery")
    }
}

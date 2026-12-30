import Darwin
import Foundation

/// Runs only in the scratch executable copied by the lifecycle test. One local
/// response exercises URLSession and an actual Process exit, not an inference engine.
enum ForegroundFixture {
    private static func listener(port: UInt16) throws -> (Int32, UInt16) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw RuntimeError("Could not create a test socket.") }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: UInt32(0x7f000001).bigEndian)
        address.sin_port = port.bigEndian
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { addr in
                bind(fd, addr, length) == 0 && getsockname(fd, addr, &length) == 0 && listen(fd, 1) == 0
            }
        }
        guard bound else { close(fd); throw RuntimeError("Could not bind test socket.") }
        return (fd, UInt16(bigEndian: address.sin_port))
    }

    static func respond() throws {
        guard let port = AppPaths.flag("--port", in: CommandLine.arguments).flatMap(UInt16.init),
              AppPaths.flag("--host", in: CommandLine.arguments) == "127.0.0.1",
              CommandLine.arguments.contains("--offline") else { throw RuntimeError("Unexpected fixture arguments") }
        signal(SIGTERM, SIG_DFL)
        alarm(12)
        let (fd, _) = try listener(port: port)
        defer { close(fd) }
        let peer = accept(fd, nil, nil)
        guard peer >= 0 else { throw RuntimeError("Could not accept test connection.") }
        var buffer = [UInt8](repeating: 0, count: 8192)
        let size = read(peer, &buffer, buffer.count)
        guard size > 0, String(decoding: buffer.prefix(size), as: UTF8.self).hasPrefix("GET /v1/models ") else {
            close(peer); throw RuntimeError("Unexpected HTTP path")
        }
        let body = #"{"object":"list","data":[{"id":"fixture/one","object":"model"}]}"#
        let response = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body
        _ = response.withCString { write(peer, $0, response.utf8.count) }
        close(peer)
        _ = pause()
    }

    @MainActor static func run(home: String) async throws {
        let root = URL(fileURLWithPath: home).appendingPathComponent("isolated-server")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let executable = root.appendingPathComponent("llama-server")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: CommandLine.arguments[0]), to: executable)
        let gguf = root.appendingPathComponent("test model.gguf")
        try Data("GGUF fixture".utf8).write(to: gguf)
        let file = RuntimeProfiles(url: root.appendingPathComponent("servers.json"))
        let (fd, port) = try listener(port: 0)
        let profile = RuntimeProfile(id: "Fixture", engine: .llamaCPP,
                                     endpoint: URL(string: "http://127.0.0.1:\(port)")!,
                                     model: gguf.path, executable: executable.path)
        try JSONEncoder().encode([profile]).write(to: file.url)
        let hub = RuntimeHub(file: file)
        try hub.reload()
        BackendChecks.rejects { try hub.start(profile) }
        close(fd)
        try hub.start(profile)
        defer { if hub.pid(profile.id) != nil { try? hub.stop(profile.id) } }
        precondition(hub.ownedInstances.count == 1 && hub.localOwner(port: Int(port)) == "Fixture")
        BackendChecks.rejects { try hub.start(profile) }
        let deadline = Date().addingTimeInterval(6)
        while hub.observations[profile.id]?.health != .ready {
            guard Date() < deadline, hub.pid(profile.id) != nil else { throw RuntimeError("The loopback fixture did not become ready.") }
            try await Task.sleep(nanoseconds: 50_000_000)
            hub.refresh(visible: true, force: true)
        }
        precondition(hub.observations[profile.id]?.models == ["fixture/one"])
        precondition(hub.observations[profile.id]?.loaded == [])
        try hub.stop(profile.id)
        while hub.observations[profile.id]?.health != .offline {
            guard Date() < deadline else { throw RuntimeError("The child process was not reaped.") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        precondition(hub.ownedInstances.isEmpty && hub.localOwner(port: Int(port)) == nil)
        BackendChecks.rejects { try hub.stop(profile.id) }
        print("PASS: occupied port refused, real loopback HTTP, owned foreground process, clean stop and reap")
    }
}

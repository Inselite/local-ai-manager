import Foundation
import Network

/// A deliberately small HTTP/1.1 transport for the local API, not a general web server.
enum ServingHTTP {
    typealias Handler = @Sendable (String, String, Data, @escaping ServingOutput) async throws -> Void
    static let maximumHeaderBytes = 16 * 1024
    static let maximumBodyBytes = 2 * 1024 * 1024

    static func run(port: Int, ready: (@Sendable () async -> Void)? = nil,
                    handler: @escaping Handler) async throws {
        guard (1...65535).contains(port) else { throw ServingError.invalid("Invalid serving port.") }
        let server = try Listener(port: port)
        try await withTaskCancellationHandler {
            defer { server.stop() }
            try await withThrowingTaskGroup(of: Void.self) { group in
                server.start()
                do {
                    for try await event in server.events {
                        switch event {
                        case .ready:
                            try Task.checkCancellation()
                            await ready?()
                        case .accepted(let connection):
                            group.addTask {
                                await serve(connection, port: port, queue: server.queue, handler: handler)
                                server.completed(connection)
                            }
                        case .completed:
                            _ = try await group.next()
                        }
                    }
                } catch {
                    server.stop()
                    group.cancelAll()
                    throw error
                }
                group.cancelAll()
            }
            try Task.checkCancellation()
        } onCancel: {
            server.stop()
        }
    }

    struct Rejection: Error {
        let status: Int
        init(_ status: Int = 400) { self.status = status }
    }

    struct Request {
        let method: String
        let path: String
        let bodyBytes: Int

        /// The header includes its final CRLFCRLF; framing is checked before invoking a route.
        static func parse(_ header: Data, port: Int) throws -> Request {
            guard header.count <= maximumHeaderBytes else { throw Rejection(431) }
            guard let text = String(data: header, encoding: .ascii), text.hasSuffix("\r\n\r\n") else {
                throw Rejection()
            }
            // CRLF is one extended grapheme cluster, not two Swift Characters.
            let lines = String(text.dropLast(2)).components(separatedBy: "\r\n")
            guard let first = lines.first else { throw Rejection() }
            let requestLine = first.split(separator: " ", omittingEmptySubsequences: false)
            guard requestLine.count == 3, requestLine[2] == "HTTP/1.1" else { throw Rejection() }
            let method = String(requestLine[0])
            guard method == "GET" || method == "POST" else { throw Rejection(405) }
            let path = String(requestLine[1])
            guard path.hasPrefix("/"), !path.hasPrefix("//"),
                  !path.contains("#"), !path.contains("\\"),
                  path.utf8.allSatisfy({ (33...126).contains($0) }) else { throw Rejection() }
            var fields: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { throw Rejection() }
                let name = String(line[..<colon])
                guard !name.isEmpty, name.utf8.allSatisfy({ byte in
                    (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) ||
                        "!#$%&'*+-.^_`|~".utf8.contains(byte)
                }) else { throw Rejection() }
                let rawValue = line[line.index(after: colon)...]
                guard rawValue.utf8.allSatisfy({ $0 == 9 || (32...126).contains($0) }) else { throw Rejection() }
                let key = name.lowercased()
                guard fields[key] == nil else { throw Rejection() }
                fields[key] = rawValue.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            }
            guard let host = fields["host"]?.lowercased(),
                  host == "127.0.0.1:\(port)" || host == "localhost:\(port)" else { throw Rejection() }
            // Node's native fetch sends a lone Sec-Fetch-Mode: cors. Browser
            // requests also carry Origin or other Fetch Metadata; reject those.
            guard fields["origin"] == nil, fields["referer"] == nil, fields["cookie"] == nil,
                  !fields.contains(where: { key, value in
                      key.hasPrefix("sec-fetch-") && !(key == "sec-fetch-mode" && value == "cors")
                  }) else { throw Rejection(403) }
            guard fields["transfer-encoding"] == nil, fields["upgrade"] == nil,
                  fields["trailer"] == nil, fields["proxy-connection"] == nil else { throw Rejection() }
            guard fields["expect"] == nil else { throw Rejection(417) }
            if let connection = fields["connection"] {
                let tokens = connection.lowercased().split(separator: ",", omittingEmptySubsequences: false)
                guard !tokens.isEmpty, tokens.allSatisfy({
                    let token = $0.trimmingCharacters(in: .whitespaces)
                    return token == "close" || token == "keep-alive"
                }) else { throw Rejection() }
            }
            var bodyBytes = 0
            if let length = fields["content-length"] {
                guard !length.isEmpty, length.utf8.allSatisfy({ (48...57).contains($0) }),
                      let count = Int(length) else { throw Rejection() }
                guard count <= maximumBodyBytes else { throw Rejection(413) }
                bodyBytes = count
            }
            if method == "POST" {
                guard fields["content-length"] != nil else { throw Rejection(411) }
                guard let contentType = fields["content-type"]?.lowercased(),
                      contentType == "application/json" || contentType == "application/json; charset=utf-8" else {
                    throw Rejection(415)
                }
            } else if bodyBytes != 0 {
                throw Rejection()
            }
            return Request(method: method, path: path, bodyBytes: bodyBytes)
        }
    }

    private enum Event: Sendable {
        case ready
        case accepted(NWConnection)
        case completed
    }

    private final class Listener: @unchecked Sendable {
        let queue = DispatchQueue(label: "local-ai.serving-http")
        let events: AsyncThrowingStream<Event, Error>
        private let continuation: AsyncThrowingStream<Event, Error>.Continuation
        private let listener: NWListener
        private let lock = NSLock()
        private var stopped = false
        private var clients: [ObjectIdentifier: NWConnection] = [:]

        init(port: Int) throws {
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            let parameters = NWParameters(tls: nil, tcp: tcp)
            parameters.allowLocalEndpointReuse = false
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: UInt16(port))!)
            listener = try NWListener(using: parameters)
            (events, continuation) = AsyncThrowingStream.makeStream()
        }

        func start() {
            listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) ?? connection.cancel() }
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready: self?.ready()
                case .failed(let error): self?.stop(error)
                default: break
                }
            }
            lock.withLock {
                if stopped { return }
                listener.start(queue: queue)
            }
        }

        private func ready() {
            lock.withLock {
                if !stopped { continuation.yield(.ready) }
            }
        }

        private func accept(_ connection: NWConnection) {
            lock.withLock {
                guard !stopped, clients.count < 16 else { connection.cancel(); return }
                clients[ObjectIdentifier(connection)] = connection
                connection.start(queue: queue)
                continuation.yield(.accepted(connection))
            }
        }

        func completed(_ connection: NWConnection) {
            connection.cancel()
            lock.withLock {
                clients.removeValue(forKey: ObjectIdentifier(connection))
                if !stopped { continuation.yield(.completed) }
            }
        }

        func stop(_ error: Error? = nil) {
            lock.withLock {
                guard !stopped else { return }
                stopped = true
                listener.cancel()
                for client in clients.values { client.cancel() }
                continuation.finish(throwing: error)
            }
        }
    }

    private struct Channel: Sendable {
        let connection: NWConnection
        let queue: DispatchQueue

        func deadline(_ seconds: Double) -> DispatchWorkItem {
            let connection = connection
            let item = DispatchWorkItem { connection.cancel() }
            queue.asyncAfter(deadline: .now() + seconds, execute: item)
            return item
        }

        func receive(maximum: Int) async throws -> (Data, Bool) {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: maximum) { data, _, complete, error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume(returning: (data ?? Data(), complete)) }
                }
            }
        }

        func send(_ bytes: Data) async throws {
            try Task.checkCancellation()
            guard !bytes.isEmpty else { return }
            let timeout = deadline(30)
            defer { timeout.cancel() }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                connection.send(content: bytes, completion: .contentProcessed { error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                })
            }
        }
    }

    private actor Response {
        let channel: Channel
        private var status: Int?
        private var mime: String?
        private var writing = false
        private var finished = false

        init(channel: Channel) { self.channel = channel }

        func output(_ status: Int, _ mime: String, _ body: Data) async throws {
            guard !writing, !finished, (200...599).contains(status), status != 204, status != 304,
                  mime == "application/json" || mime == "text/event-stream" ||
                  mime == "application/json; charset=utf-8" || mime == "text/event-stream; charset=utf-8" else {
                throw ServingError.invalid("Invalid serving response.")
            }
            writing = true
            defer { writing = false }
            let streaming = mime.hasPrefix("text/event-stream")
            if let previous = self.status {
                guard previous == status, self.mime == mime, streaming else {
                    throw ServingError.invalid("Response already started.")
                }
            } else {
                self.status = status
                self.mime = mime
                let framing = streaming ? "Transfer-Encoding: chunked\r\nCache-Control: no-cache\r\n" : "Content-Length: \(body.count)\r\n"
                let header = "HTTP/1.1 \(status) \(ServingHTTP.reason(status))\r\nContent-Type: \(mime)\r\nConnection: close\r\nX-Content-Type-Options: nosniff\r\n\(framing)\r\n"
                try await channel.send(Data(header.utf8))
            }
            if streaming {
                if !body.isEmpty {
                    try await channel.send(Data((String(body.count, radix: 16) + "\r\n").utf8))
                    try await channel.send(body)
                    try await channel.send(Data("\r\n".utf8))
                }
            } else {
                finished = true
                try await channel.send(body)
            }
        }

        func finish() async throws {
            guard !writing else { throw ServingError.invalid("Concurrent serving output.") }
            if !finished, mime?.hasPrefix("text/event-stream") == true {
                finished = true
                try await channel.send(Data("0\r\n\r\n".utf8))
            }
        }
    }

    private static func serve(_ connection: NWConnection, port: Int, queue: DispatchQueue,
                              handler: @escaping Handler) async {
        let channel = Channel(connection: connection, queue: queue)
        await withTaskCancellationHandler {
            defer { connection.cancel() }
            let inputTimeout = channel.deadline(15)
            let request: Request
            var body: Data
            do {
                var buffer = Data()
                let separator = Data("\r\n\r\n".utf8)
                while buffer.range(of: separator) == nil {
                    guard buffer.count < maximumHeaderBytes else { throw Rejection(431) }
                    let (bytes, ended) = try await channel.receive(maximum: maximumHeaderBytes - buffer.count)
                    buffer.append(bytes)
                    if ended && buffer.range(of: separator) == nil { throw Rejection() }
                }
                let boundary = buffer.range(of: separator)!.upperBound
                request = try Request.parse(buffer[..<boundary], port: port)
                body = Data(buffer[boundary...])
                guard body.count <= request.bodyBytes else { throw Rejection() }
                while body.count < request.bodyBytes {
                    // Read one extra byte so an already-buffered pipelined request is rejected.
                    let (bytes, ended) = try await channel.receive(maximum: min(64 * 1024, request.bodyBytes - body.count + 1))
                    body.append(bytes)
                    guard body.count <= request.bodyBytes else { throw Rejection() }
                    if ended && body.count != request.bodyBytes { throw Rejection() }
                }
                inputTimeout.cancel()
            } catch {
                inputTimeout.cancel()
                if let rejection = error as? Rejection, !Task.isCancelled {
                    let response = Response(channel: channel)
                    try? await response.output(rejection.status, "application/json", Data("{\"error\":{\"message\":\"Request rejected.\"}}".utf8))
                }
                return
            }
            let servingTimeout = channel.deadline(300)
            defer { servingTimeout.cancel() }
            let response = Response(channel: channel)
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    do {
                        try await handler(request.method, request.path, body) { status, mime, bytes in
                            try await response.output(status, mime, bytes)
                        }
                        try await response.finish()
                    } catch {
                        // Route errors belong to the handler. Never append an error to a partial stream.
                    }
                }
                group.addTask {
                    // EOF cancels generation; extra bytes are prohibited pipelining, not another request.
                    _ = try? await channel.receive(maximum: 1)
                }
                _ = await group.next()
                connection.cancel()
                group.cancelAll()
                await group.waitForAll()
            }
        } onCancel: {
            connection.cancel()
        }
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 202: return "Accepted"
        case 400: return "Bad Request"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 409: return "Conflict"
        case 411: return "Length Required"
        case 413: return "Content Too Large"
        case 415: return "Unsupported Media Type"
        case 417: return "Expectation Failed"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        case 502: return "Bad Gateway"
        case 503: return "Service Unavailable"
        default: return "Response"
        }
    }
}

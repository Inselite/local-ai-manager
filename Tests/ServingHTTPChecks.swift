import Foundation

enum ServingHTTPChecks {
    static func run() async throws {
        func parse(_ first: String, _ fields: [String]) throws -> ServingHTTP.Request {
            let header = ([first] + fields + ["", ""]).joined(separator: "\r\n")
            return try ServingHTTP.Request.parse(Data(header.utf8), port: 11480)
        }
        let host = "Host: 127.0.0.1:11480"
        let json = "Content-Type: application/json; charset=utf-8"
        let post = "POST /v1/chat/completions HTTP/1.1"
        let size = "Content-Length: 125"
        let request = try parse(post, [host, json, size])
        precondition(request.bodyBytes == 125 && request.path == "/v1/chat/completions")
        let health = try parse("GET /health HTTP/1.1", ["Host: localhost:11480"])
        precondition(health.method == "GET" && health.bodyBytes == 0)
        let node = try parse(post, [host, json, size, "Sec-Fetch-Mode: cors"])
        precondition(node.path == request.path && node.bodyBytes == request.bodyBytes)
        for fields in [[host, host, json, size], ["Host: example.invalid:11480", json, size], [host, json, size, "Origin: null"],
                       [host, json, size, "Sec-Fetch-Mode: cors", "Sec-Fetch-Site: cross-site"],
                       [host, json, size, "Sec-Fetch-Mode: cors", "Origin: http://example.invalid"],
                       [host, json, size, "Transfer-Encoding: chunked"], [host, json, size, "content-length: 125"],
                       [host, json, "Content-Length: 2097153"], [host, "Content-Type: text/plain", size],
                       [host, json, "Content-Length: -1"], [host, json], [host, json, size, "User-Agent: " + String(repeating: "x", count: 16384)]] {
            do { _ = try parse(post, fields); preconditionFailure("Invalid HTTP framing was accepted") }
            catch is ServingHTTP.Rejection {}
        }
    }
}

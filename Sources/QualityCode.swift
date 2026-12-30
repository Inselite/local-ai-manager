import Darwin
import Foundation

/// Generated text is never executable source: only the bounded AST below can emit code.
enum QualityCode {
    enum Language { case swift, python }

    private static let cases: [(Int, Int)] = [
        (0, -100), (0, 100), (1, 0), (1, 1), (99, 1), (100, 1),
        (101, 1), (199, 50), (200, 50), (999_999, 33), (1_000_000, 0),
        (1_000_000, 99), (1_000_000, 100), (1_000_000, 200),
        (12_345, -100), (12_345, -1), (12_345, 0), (12_345, 100),
        (12_345, 101), (7, 75), (999_999, 1), (1_000_000, 50)
    ]

    static func run(_ language: Language, session: QualitySession) async throws -> QualityVerdict {
        try Task.checkCancellation()
        let division = language == .swift ? "/" : "//"
        let prompt = """
        Return JSON with only an expression string for a pure integer function in \(language == .swift ? "Swift" : "Python").
        Inputs: price is integer cents from 0 through 1000000; discount is an integer percent from -100 through 200.
        Clamp discount to [0,100], apply that percent discount to price, then round the remaining cents down.
        Allowed expression syntax ONLY: decimal integer literals 0 through 1000000, price, discount, parentheses,
        binary + - * \(division), unary -, and min(a,b) or max(a,b) with exactly two arguments.
        Division must have a provably nonnegative numerator and strictly positive denominator.
        No other identifiers, calls, operators, strings, comments, statements, imports or member access.
        Use at most 512 ASCII characters, 96 syntax nodes and nesting depth 24; all intermediate integer ranges
        must stay within +/-1000000000000 over the entire input domain. Use plain JSON without string escapes.
        """
        let schema: [String: Any] = [
            "type": "object", "properties": ["expression": ["type": "string", "maxLength": 512]],
            "required": ["expression"], "additionalProperties": false
        ]
        let reply = try await session.chat([["role": "user", "content": prompt]], schema: schema)
        return try await evaluate(reply, language: language)
    }

    // Internal entry points also exercise the exact production gate in regression checks.
    static func accepts(_ expression: String, language: Language) -> Bool {
        (try? Parser(expression, language: language).parse()) != nil
    }

    static func evaluate(_ reply: QualityReply, language: Language) async throws -> QualityVerdict {
        try Task.checkCancellation()
        let total = cases.count
        if reply.finish == "length" { return QualityVerdict(.tokenLimit, total: total) }
        guard reply.finish == "stop", reply.calls.isEmpty,
              let expression = expression(in: reply.text) else {
            return QualityVerdict(.invalidFormat, total: total)
        }
        guard let tree = try? Parser(expression, language: language).parse() else {
            return QualityVerdict(.rejectedCode, total: total)
        }
        do {
            let values = try await execute(tree, language: language)
            guard values.count == total else { return QualityVerdict(.wrongAnswer, total: total) }
            let passed = zip(cases, values).filter { input, actual in
                actual == input.0 * (100 - min(100, max(0, input.1))) / 100
            }.count
            return QualityVerdict(passed == total ? .passed : .wrongAnswer, passed: passed, total: total)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // No generated source, response text, paths or tool diagnostics escape this boundary.
            return QualityVerdict(.unavailable, total: total)
        }
    }

    private static func expression(in text: String) -> String? {
        guard text.utf8.count <= 2048,
              let data = text.data(using: .utf8),
              (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else { return nil }
        // An exact envelope rejects duplicate/unknown fields and escaped or multiline string payloads.
        let pattern = #"\A[ \t\r\n]*\{[ \t\r\n]*"expression"[ \t\r\n]*:[ \t\r\n]*"([^"\\\r\n]*)"[ \t\r\n]*\}[ \t\r\n]*\z"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    private enum Failure: Error { case invalid, unavailable }

    private indirect enum Node {
        case number(Int), price, discount, negate(Node), binary(UInt8, Node, Node), minimum(Node, Node), maximum(Node, Node)

        func source(_ language: Language) -> String {
            switch self {
            case .number(let n): return String(n)
            case .price: return "price"
            case .discount: return "discount"
            case .negate(let n): return "(-\(n.source(language)))"
            case .binary(let op, let a, let b):
                let symbol = op == 47 && language == .python ? "//" : String(UnicodeScalar(op))
                return "(\(a.source(language))\(symbol)\(b.source(language)))"
            case .minimum(let a, let b): return "min(\(a.source(language)),\(b.source(language)))"
            case .maximum(let a, let b): return "max(\(a.source(language)),\(b.source(language)))"
            }
        }
    }

    private struct Term {
        let node: Node
        let low: Int
        let high: Int
        let depth: Int
    }

    private final class Parser {
        private let bytes: [UInt8]
        private let language: Language
        private var position = 0
        private var nodes = 0
        private var nesting = 0

        init(_ text: String, language: Language) {
            // Bound before allocating the tokenizer buffer.
            bytes = text.utf8.count <= 512 ? Array(text.utf8) : []
            self.language = language
        }

        func parse() throws -> Node {
            guard !bytes.isEmpty else { throw Failure.invalid }
            let result = try sum()
            whitespace()
            guard position == bytes.count else { throw Failure.invalid }
            return result.node
        }

        private func whitespace() {
            while position < bytes.count && (bytes[position] == 32 || bytes[position] == 9) { position += 1 }
        }

        private func take(_ byte: UInt8) -> Bool {
            whitespace()
            guard position < bytes.count, bytes[position] == byte else { return false }
            position += 1
            return true
        }

        private func term(_ node: Node, _ low: Int, _ high: Int, depth: Int = 1) throws -> Term {
            nodes += 1
            guard nodes <= 96, depth <= 24, low >= -1_000_000_000_000, high <= 1_000_000_000_000 else {
                throw Failure.invalid
            }
            return Term(node: node, low: low, high: high, depth: depth)
        }

        private func sum() throws -> Term {
            var a = try product()
            while true {
                if take(43) {
                    let b = try product()
                    a = try term(.binary(43, a.node, b.node), a.low + b.low, a.high + b.high, depth: max(a.depth, b.depth) + 1)
                } else if take(45) {
                    let b = try product()
                    a = try term(.binary(45, a.node, b.node), a.low - b.high, a.high - b.low, depth: max(a.depth, b.depth) + 1)
                } else { return a }
            }
        }

        private func product() throws -> Term {
            var a = try atom()
            while true {
                if take(42) {
                    let b = try atom()
                    var extrema: [Int] = []
                    for x in [a.low, a.high] {
                        for y in [b.low, b.high] {
                            let (value, overflow) = x.multipliedReportingOverflow(by: y)
                            guard !overflow else { throw Failure.invalid }
                            extrema.append(value)
                        }
                    }
                    a = try term(.binary(42, a.node, b.node), extrema.min()!, extrema.max()!, depth: max(a.depth, b.depth) + 1)
                } else if take(47) {
                    // Whitespace between Python's two slashes is not an operator.
                    if language == .python {
                        guard position < bytes.count, bytes[position] == 47 else { throw Failure.invalid }
                        position += 1
                    }
                    let b = try atom()
                    guard a.low >= 0, b.low > 0 else { throw Failure.invalid }
                    a = try term(.binary(47, a.node, b.node), a.low / b.high, a.high / b.low, depth: max(a.depth, b.depth) + 1)
                } else { return a }
            }
        }

        private func atom() throws -> Term {
            nesting += 1
            defer { nesting -= 1 }
            guard nesting <= 24 else { throw Failure.invalid }
            if take(45) {
                let a = try atom()
                return try term(.negate(a.node), -a.high, -a.low, depth: a.depth + 1)
            }
            if take(40) {
                let a = try sum()
                guard take(41) else { throw Failure.invalid }
                return a
            }
            whitespace()
            let start = position
            while position < bytes.count && bytes[position] >= 48 && bytes[position] <= 57 { position += 1 }
            if position > start {
                guard position - start <= 7,
                      let n = Int(String(decoding: bytes[start..<position], as: UTF8.self)), n <= 1_000_000 else { throw Failure.invalid }
                return try term(.number(n), n, n)
            }
            while position < bytes.count && bytes[position] >= 97 && bytes[position] <= 122 { position += 1 }
            let name = String(decoding: bytes[start..<position], as: UTF8.self)
            if name == "price" { return try term(.price, 0, 1_000_000) }
            if name == "discount" { return try term(.discount, -100, 200) }
            guard name == "min" || name == "max", take(40) else { throw Failure.invalid }
            let a = try sum()
            guard take(44) else { throw Failure.invalid }
            let b = try sum()
            guard take(41) else { throw Failure.invalid }
            let depth = max(a.depth, b.depth) + 1
            if name == "min" {
                return try term(.minimum(a.node, b.node), min(a.low, b.low), min(a.high, b.high), depth: depth)
            }
            return try term(.maximum(a.node, b.node), max(a.low, b.low), max(a.high, b.high), depth: depth)
        }
    }

    private static func execute(_ tree: Node, language: Language) async throws -> [Int] {
        try Task.checkCancellation()
        let manager = FileManager.default
        let tool = language == .swift ? "/usr/bin/swiftc" : "/usr/bin/python3"
        guard manager.isExecutableFile(atPath: tool), manager.isExecutableFile(atPath: "/usr/bin/sandbox-exec") else {
            throw Failure.unavailable
        }
        var template = Array("/private/tmp/local-ai-quality-code.XXXXXX".utf8CString)
        guard mkdtemp(&template) != nil else { throw Failure.unavailable }
        let home = URL(fileURLWithPath: String(cString: template), isDirectory: true)
        defer { try? manager.removeItem(at: home) }
        let environment = ["HOME": home.path, "CFFIXED_USER_HOME": home.path,
                           "TMPDIR": home.path + "/", "PATH": "/usr/bin:/bin", "LANG": "C", "LC_ALL": "C",
                           "CLANG_MODULE_CACHE_PATH": home.appendingPathComponent("cache").path,
                           "SWIFT_MODULECACHE_PATH": home.appendingPathComponent("cache").path,
                           "XCRUN_CACHE_DIR": home.path]
        // The only write destination is this 0700 directory. Generated ASTs have no I/O primitives;
        // the additional OS boundary also denies network access to the entire process group.
        let profile = """
        (version 1)
        (allow default)
        (deny network*)
        (deny file-read-data (subpath "/Users") (subpath "/Volumes"))
        (deny file-write*)
        (allow file-write* (subpath "\(home.path)") (literal "/dev/null"))
        """
        let expression = tree.source(language)
        let source: String
        let filename: String
        if language == .swift {
            filename = "exercise.swift"
            let inputs = cases.map { "(\($0.0),\($0.1))" }.joined(separator: ",")
            source = """
            import Darwin
            func answer(_ price: Int, _ discount: Int) -> Int { return \(expression) }
            let inputs: [(Int, Int)] = [\(inputs)]
            let result = inputs.map { String(answer($0.0, $0.1)) }.joined(separator: "\\n")
            // Foundation's atomic replacement may stage outside the sandbox.
            guard let file = fopen("result", "wx") else { exit(1) }
            guard fputs(result, file) >= 0, fclose(file) == 0 else { exit(1) }
            """
        } else {
            filename = "exercise.py"
            let inputs = cases.map { "(\($0.0),\($0.1))" }.joined(separator: ",")
            source = """
            def answer(price, discount):
                return \(expression)
            inputs = [\(inputs)]
            with open('result', 'x', encoding='ascii') as output:
                output.write('\\n'.join(str(answer(price, discount)) for price, discount in inputs))
            """
        }
        try Data(source.utf8).write(to: home.appendingPathComponent(filename), options: .atomic)
        if language == .swift {
            try await launch(tool, arguments: ["-swift-version", "5", "-module-cache-path", home.appendingPathComponent("cache").path,
                                               filename, "-o", home.appendingPathComponent("exercise").path],
                             environment: environment, home: home, profile: profile, seconds: 30)
            guard manager.isExecutableFile(atPath: home.appendingPathComponent("exercise").path) else { throw Failure.unavailable }
            try await launch(home.appendingPathComponent("exercise").path, arguments: [], environment: environment,
                             home: home, profile: profile, seconds: 5)
        } else {
            try await launch(tool, arguments: ["-I", "-S", "-B", filename], environment: environment,
                             home: home, profile: profile, seconds: 5)
        }
        try Task.checkCancellation()
        let output = home.appendingPathComponent("result")
        guard let size = try output.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 1024 else { throw Failure.unavailable }
        let data = try Data(contentsOf: output)
        guard let text = String(data: data, encoding: .ascii) else { throw Failure.unavailable }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count == cases.count else { return [] }
        var values: [Int] = []
        for line in lines {
            guard let value = Int(line), String(value) == line else { return [] }
            values.append(value)
        }
        return values
    }

    private static func launch(_ binary: String, arguments: [String], environment: [String: String],
                               home: URL, profile: String, seconds: Int) async throws {
        try Task.checkCancellation()
        let child = try BenchmarkChild(binary: URL(fileURLWithPath: "/usr/bin/sandbox-exec"),
                                       arguments: ["-p", profile, binary] + arguments, environment: environment, home: home)
        do {
            let deadline = ContinuousClock.now + .seconds(seconds)
            while child.running {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw Failure.unavailable }
                try await Task.sleep(for: .milliseconds(20))
            }
            await child.stop()
            try Task.checkCancellation()
            guard child.exitedSuccessfully else { throw Failure.unavailable }
        } catch {
            await child.stop()
            throw error
        }
    }
}

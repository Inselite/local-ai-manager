import Foundation

struct MlxProcess {
    let pid: Int
    let rssKB: Int
    let port: Int
    let path: String?
    let vision: Bool

    // Match a command, not a mention of one in a shell, editor or build invocation.
    private static let server = try? NSRegularExpression(pattern:
        #"^(?:(?:/(?:[^/\s]+/)+)?[Pp]ython(?:3(?:\.\d+)?)?\s+(?:-\w+\s+)*)?(?:/(?:[^/\s]+/)+)?mlx_(v?lm)(?:[./]server(?:\.py)?)(?=\s|$)"#)

    init?(line: Substring) {
        let parts = line.split(separator: " ", maxSplits: 2)
        guard parts.count == 3, let pid = Int(parts[0]), pid > 1, let rss = Int(parts[1]) else { return nil }
        let command = String(parts[2]).trimmingCharacters(in: .whitespaces)
        let range = NSRange(command.startIndex..., in: command)
        guard let match = Self.server?.firstMatch(in: command, range: range),
              let variant = Range(match.range(at: 1), in: command) else { return nil }
        self.pid = pid
        rssKB = rss
        vision = command[variant] == "vlm"
        func argument(_ flag: String) -> String? {
            guard let start = command.range(of: " "+flag+"[ =]", options: .regularExpression)?.upperBound else { return nil }
            let rest = command[start...]
            return String(rest[..<(rest.range(of: " --")?.lowerBound ?? rest.endIndex)]).trimmingCharacters(in: .whitespaces)
        }
        port = argument("--port").flatMap(Int.init) ?? 0
        path = argument("--model")
    }

    static func discover(pid: Int? = nil) -> [MlxProcess]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = (pid.map { ["-p", String($0)] } ?? ["-ax"]) + ["-ww", "-o", "pid=,rss=,command="]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { line in
            guard line.contains("mlx_") else { return nil }
            return MlxProcess(line: line)
        }
    }

    static func isCurrent(_ server: MlxServerState, pid: Int) -> Bool {
        guard let current = discover(pid: pid)?.first else { return false }
        return current.pid == pid && current.port == server.port && current.path == server.modelPath
    }
}

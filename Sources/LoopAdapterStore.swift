import Foundation
import CryptoKit
import Darwin

/// Only the two pinned, small MLX adapters belong here; never a model or HF cache.
struct LoopAdapterStore: Sendable {
    private let root: URL
    private static let revision = "1574631bdf25566d969a65292cc41234da4228c8"
    private static let manifestName = "loop_adapter_mlx.json"
    private static let weightsName = "loop_adapter_mlx.safetensors"
    private static let names = Set([manifestName, weightsName])

    init(root: URL = URL(fileURLWithPath: AppPaths.stateDir + "/loop-adapters")) {
        self.root = root
    }

    private struct Pin {
        let passes: Int
        let manifestSHA: String
        let weightSHA: String
        let weightBytes: Int
        var folder: String { "default_t\(passes)" }
        var files: [(name: String, bytes: Int, sha: String)] {
            [(LoopAdapterStore.manifestName, 799, manifestSHA),
             (LoopAdapterStore.weightsName, weightBytes, weightSHA)]
        }
    }

    private static func pin(_ passes: Int) throws -> Pin {
        switch passes {
        case 2:
            return Pin(passes: 2, manifestSHA: "614a2011c0f32c84901ca74021c77368bb0f91f8db8b3e1a16b40e28a60b1cc3",
                       weightSHA: "29ad0883ac13cae577831a80fd68779f416fac9efb453212aef7c17526b42833", weightBytes: 23_891_136)
        case 3:
            return Pin(passes: 3, manifestSHA: "b7ad4f04d3fd4265a3a7a4ad7a08de13ef24db60d0053e0c539336e63c0cc0f8",
                       weightSHA: "48a982575a45f3da3a5afb3845418cf8ba154d68e696b377ee6262486d498d66", weightBytes: 24_515_568)
        default: throw RuntimeError("Loop adapters support exactly two or three passes.")
        }
    }

    static func digest(_ passes: Int) throws -> String { try pin(passes).weightSHA }

    /// Incomplete installations can still be removed from the UI.
    func present(_ passes: Int) -> Bool {
        guard let pin = try? Self.pin(passes), let parent = try? Self.directory(root) else { return false }
        defer { close(parent) }
        return (try? Self.exists(parent, pin.folder)) == true
    }

    /// A passive catalog hint, not an integrity claim. Verification hashes both files.
    func installed(_ passes: Int) -> Bool {
        guard let pin = try? Self.pin(passes), let parent = try? Self.directory(root) else { return false }
        defer { close(parent) }
        guard let folder = try? Self.childDirectory(parent, pin.folder) else { return false }
        defer { close(folder) }
        guard (try? Self.entries(folder)) == Self.names else { return false }
        return pin.files.allSatisfy { file in
            var info = stat()
            return fstatat(folder, file.name, &info, AT_SYMLINK_NOFOLLOW) == 0
                && (info.st_mode & S_IFMT) == S_IFREG && info.st_size == file.bytes
        }
    }

    func verify(_ passes: Int) throws -> URL {
        let pin = try Self.pin(passes)
        let parent = try Self.directory(root)
        defer { close(parent) }
        let folder = try Self.childDirectory(parent, pin.folder)
        defer { close(folder) }
        try Self.verify(folder, pin: pin)
        return root.appendingPathComponent(pin.folder, isDirectory: true)
    }

    func install(_ passes: Int) async throws {
        let pin = try Self.pin(passes)
        try Task.checkCancellation()
        let parent = try Self.directory(root, create: true)
        defer { close(parent) }
        if try Self.exists(parent, pin.folder) {
            let folder = try Self.childDirectory(parent, pin.folder)
            defer { close(folder) }
            try Self.verify(folder, pin: pin)
            return
        }
        let stage = ".install-" + UUID().uuidString
        let folder = try Self.makeDirectory(parent, stage)
        var published = false
        defer {
            if !published { Self.discardStage(parent, stage, folder) }
            close(folder)
        }
        for file in pin.files {
            try Task.checkCancellation()
            let url = URL(string: "https://huggingface.co/sliderforthewin/Looped-Qwen4-35B-A3B/resolve/\(Self.revision)/mlx/\(pin.folder)/\(file.name)")!
            let fd = try Self.newFile(folder, file.name)
            do {
                try await Self.download(url, to: fd, bytes: file.bytes)
                guard fsync(fd) == 0 else { throw RuntimeError("Cannot flush the loop adapter download.") }
                close(fd)
            } catch {
                close(fd)
                throw error
            }
        }
        try Self.verify(folder, pin: pin)
        try Task.checkCancellation()
        try Self.publish(parent, stage, to: parent, name: pin.folder, folder: folder)
        published = true
    }

    /// Only known filenames are unlinked; corrupt bytes need not verify for removal.
    /// A redirected directory or any unrelated entry makes removal refuse all changes.
    func remove(_ passes: Int) throws {
        let pin = try Self.pin(passes)
        // Missing stores and missing installations are already removed.
        guard let parent = try Self.existingDirectory(root) else { return }
        defer { close(parent) }
        guard try Self.exists(parent, pin.folder) else { return }
        let folder = try Self.childDirectory(parent, pin.folder)
        defer { close(folder) }
        let entries = try Self.entries(folder)
        guard entries.isSubset(of: Self.names) else {
            throw RuntimeError("The adapter folder contains unrelated files; nothing was removed.")
        }
        for name in entries {
            var info = stat()
            guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  (info.st_mode & S_IFMT) == S_IFREG || (info.st_mode & S_IFMT) == S_IFLNK else {
                throw RuntimeError("The adapter folder contains an unexpected entry; nothing was removed.")
            }
        }
        for name in entries {
            guard unlinkat(folder, name, 0) == 0 else { throw RuntimeError("Cannot remove the damaged loop adapter file.") }
        }
        guard unlinkat(parent, pin.folder, AT_REMOVEDIR) == 0 else { throw RuntimeError("Cannot remove the loop adapter folder.") }
    }

    /// Copies and hashes the copied bytes, never hard-links to the mutable store.
    /// Publication cannot overwrite a preexisting destination (including dangling links).
    func snapshot(_ passes: Int, to destination: URL) throws -> URL {
        let pin = try Self.pin(passes)
        let sourceParent = try Self.directory(root)
        defer { close(sourceParent) }
        let source = try Self.childDirectory(sourceParent, pin.folder)
        defer { close(source) }
        guard try Self.entries(source) == Self.names else { throw RuntimeError("Unexpected loop adapter files.") }
        guard destination.isFileURL, !["", "/", ".", ".."].contains(destination.lastPathComponent) else {
            throw RuntimeError("Choose a new local directory for the adapter snapshot.")
        }
        let parent = try Self.directory(destination.deletingLastPathComponent())
        defer { close(parent) }
        let name = destination.lastPathComponent
        guard !(try Self.exists(parent, name)) else { throw RuntimeError("The adapter snapshot destination already exists.") }
        let stage = ".loop-snapshot-" + UUID().uuidString
        let folder = try Self.makeDirectory(parent, stage)
        var published = false
        defer {
            if !published { Self.discardStage(parent, stage, folder) }
            close(folder)
        }
        for file in pin.files {
            let output = try Self.newFile(folder, file.name)
            do {
                try Self.hashFile(source, file: file, copyingTo: output)
                guard fsync(output) == 0 else { throw RuntimeError("Cannot flush the adapter snapshot.") }
                close(output)
            } catch {
                close(output)
                throw error
            }
        }
        try Task.checkCancellation()
        try Self.publish(parent, stage, to: parent, name: name, folder: folder)
        published = true
        return destination
    }

    private static func verify(_ directory: Int32, pin: Pin) throws {
        guard try entries(directory) == names else { throw RuntimeError("Unexpected loop adapter files.") }
        for file in pin.files { try hashFile(directory, file: file) }
    }

    private static func hashFile(_ directory: Int32, file: (name: String, bytes: Int, sha: String), copyingTo output: Int32? = nil) throws {
        let fd = openat(directory, file.name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw RuntimeError("Cannot open the loop adapter file safely.") }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size == file.bytes else {
            throw RuntimeError("The loop adapter file is incomplete or has an unexpected size.")
        }
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 64 << 10, alignment: 16)
        defer { buffer.deallocate() }
        var digest = SHA256()
        var total = 0
        while true {
            try Task.checkCancellation()
            let count = Darwin.read(fd, buffer.baseAddress, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw RuntimeError("Cannot read the loop adapter file.") }
            if count == 0 { break }
            guard count <= file.bytes - total else { throw RuntimeError("The loop adapter file grew during verification.") }
            total += count
            digest.update(bufferPointer: UnsafeRawBufferPointer(start: buffer.baseAddress, count: count))
            if let output { try writeAll(output, UnsafeRawBufferPointer(start: buffer.baseAddress, count: count)) }
        }
        let sha = digest.finalize().map { String(format: "%02x", $0) }.joined()
        guard total == file.bytes, sha == file.sha else { throw RuntimeError("Loop adapter SHA-256 verification failed. Remove the damaged adapter before reinstalling.") }
    }

    private static func writeAll(_ fd: Int32, _ bytes: UnsafeRawBufferPointer) throws {
        var offset = 0
        while offset < bytes.count {
            let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw RuntimeError("Cannot write the loop adapter file.") }
            offset += count
        }
    }

    private static func download(_ url: URL, to fd: Int32, bytes expected: Int) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 180
        let session = URLSession(configuration: configuration, delegate: LoopAdapterDownloadPolicy(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let finalURL = http.url, LoopAdapterDownloadPolicy.allowed(finalURL),
              http.expectedContentLength == -1 || http.expectedContentLength == Int64(expected),
              http.value(forHTTPHeaderField: "Content-Encoding").map({ $0.lowercased() == "identity" }) ?? true else {
            throw RuntimeError("The pinned loop adapter download returned an unexpected HTTPS response.")
        }
        var chunk = Data()
        chunk.reserveCapacity(64 << 10)
        var total = 0
        for try await byte in bytes {
            guard total < expected else { throw RuntimeError("The loop adapter download exceeded its pinned size.") }
            chunk.append(byte)
            total += 1
            if chunk.count == 64 << 10 {
                try Task.checkCancellation()
                try chunk.withUnsafeBytes { try writeAll(fd, $0) }
                chunk.removeAll(keepingCapacity: true)
            }
        }
        try Task.checkCancellation()
        guard total == expected else { throw RuntimeError("The loop adapter download is incomplete.") }
        if !chunk.isEmpty { try chunk.withUnsafeBytes { try writeAll(fd, $0) } }
    }

    // Walk descriptors from /: no symlinked root, ancestor, package or destination.
    private static func directory(_ url: URL, create: Bool = false) throws -> Int32 {
        guard let fd = try walk(url, create: create) else { throw RuntimeError("The loop adapter directory is missing.") }
        return fd
    }

    private static func existingDirectory(_ url: URL) throws -> Int32? { try walk(url, create: false) }

    private static func walk(_ url: URL, create: Bool) throws -> Int32? {
        guard url.isFileURL, url.path.hasPrefix("/") else { throw RuntimeError("Loop adapters require a local absolute directory.") }
        var fd = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw RuntimeError("Cannot open the local filesystem.") }
        do {
            // Foundation may rewrite an existing /private/var path to /var,
            // a system symlink. Walk its physical spelling, never arbitrary links.
            var parts = url.pathComponents.dropFirst()
            if parts.first == "var" || parts.first == "tmp" { parts.insert("private", at: parts.startIndex) }
            guard !parts.contains(".."), !parts.contains(".") else { throw RuntimeError("Invalid adapter path.") }
            for name in parts {
                if create, mkdirat(fd, name, 0o700) != 0, errno != EEXIST {
                    throw RuntimeError("Cannot create the loop adapter directory.")
                }
                let next = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                if next < 0, errno == ENOENT, !create { close(fd); return nil }
                guard next >= 0 else { throw RuntimeError("Refusing a redirected or invalid loop adapter directory.") }
                close(fd)
                fd = next
            }
            return fd
        } catch { close(fd); throw error }
    }

    private static func childDirectory(_ parent: Int32, _ name: String) throws -> Int32 {
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw RuntimeError("The loop adapter folder is missing or redirected.") }
        return fd
    }

    private static func makeDirectory(_ parent: Int32, _ name: String) throws -> Int32 {
        guard mkdirat(parent, name, 0o700) == 0 else { throw RuntimeError("Cannot create a private adapter staging directory.") }
        return try childDirectory(parent, name)
    }

    private static func newFile(_ parent: Int32, _ name: String) throws -> Int32 {
        let fd = openat(parent, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw RuntimeError("Cannot create a private loop adapter file.") }
        return fd
    }

    private static func exists(_ parent: Int32, _ name: String) throws -> Bool {
        var info = stat()
        if fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return true }
        guard errno == ENOENT else { throw RuntimeError("Cannot inspect the loop adapter destination.") }
        return false
    }

    private static func entries(_ directory: Int32) throws -> Set<String> {
        // A fresh descriptor avoids sharing readdir's offset with earlier scans.
        let fd = openat(directory, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw RuntimeError("Cannot inspect the loop adapter directory.") }
        guard let stream = fdopendir(fd) else { close(fd); throw RuntimeError("Cannot list the loop adapter directory.") }
        defer { closedir(stream) }
        var names: Set<String> = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw RuntimeError("Cannot read the loop adapter directory.") }
                return names
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name != ".", name != ".." { names.insert(name) }
            guard names.count <= 2 else { throw RuntimeError("The adapter folder contains unrelated files; nothing was changed.") }
        }
    }

    private static func publish(_ parent: Int32, _ stage: String, to destinationParent: Int32, name: String, folder: Int32) throws {
        guard fsync(folder) == 0,
              renameatx_np(parent, stage, destinationParent, name, UInt32(RENAME_EXCL)) == 0 else {
            throw RuntimeError("Cannot publish the verified adapter without replacing an existing directory.")
        }
        _ = fsync(destinationParent)
    }

    private static func discardStage(_ parent: Int32, _ name: String, _ folder: Int32) {
        // Only our two filenames, only inside the descriptor we created. Never recurse.
        for file in names { _ = unlinkat(folder, file, 0) }
        _ = unlinkat(parent, name, AT_REMOVEDIR)
    }
}

private final class LoopAdapterDownloadPolicy: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var redirects = 0
    private static let hosts: Set<String> = ["huggingface.co", "cdn-lfs.huggingface.co", "cdn-lfs.hf.co", "cdn-lfs-us-1.hf.co",
                                             "cas-bridge.xethub.hf.co", "us.aws.cdn.hf.co", "eu.aws.cdn.hf.co"]

    static func allowed(_ url: URL) -> Bool {
        return url.scheme == "https" && url.user == nil && url.password == nil
            && (url.port == nil || url.port == 443) && url.host.map { hosts.contains($0.lowercased()) } == true
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        let count = lock.withLock { redirects += 1; return redirects }
        guard count <= 5, let url = request.url, Self.allowed(url) else { completionHandler(nil); return }
        var request = request
        request.setValue(nil, forHTTPHeaderField: "Authorization")
        request.setValue(nil, forHTTPHeaderField: "Cookie")
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        Self.authenticate(challenge, completionHandler)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        Self.authenticate(challenge, completionHandler)
    }

    private static func authenticate(_ challenge: URLAuthenticationChallenge,
                                     _ completion: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completion(challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
                   ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
    }
}

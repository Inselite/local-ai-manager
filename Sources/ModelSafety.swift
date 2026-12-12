import Foundation
import Darwin

/// A configured model may be an HF ID, a symlink, or a particular snapshot.
struct ModelLocation {
    let repo: String?
    let directory: String

    func matches(_ value: String?) -> Bool {
        guard let value, !value.isEmpty else { return false }
        if let repo, repo.caseInsensitiveCompare(value) == .orderedSame { return true }
        let dir = URL(fileURLWithPath: directory).resolvingSymlinksInPath().path
        let path = URL(fileURLWithPath: AppPaths.expand(value)).resolvingSymlinksInPath().path
        return path == dir || path.hasPrefix(dir + "/")
    }
}

struct ModelOperationError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Missing and unreadable are different states. Never use an empty array to recover
/// from a read error, or rewrite user entries from the normalized runtime objects.
struct ServerFile {
    let url: URL
    typealias Entry = [String: Any]

    func entries() throws -> [Entry] {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
        guard let rows = try? JSONSerialization.jsonObject(with: data) as? [Entry] else {
            throw ModelOperationError("Check mlx_servers.json. It must contain a list of servers. Your file hasn’t been changed.")
        }
        return rows
    }

    func update(_ edit: (inout [Entry]) -> Bool) throws {
        var rows = try entries()
        guard edit(&rows) else { return }
        let data = try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .withoutEscapingSlashes])
        try data.write(to: url, options: .atomic)
    }
}

extension LibraryScanner {
    /// Hold both stores in stable order until the very last unlink. Do not create a
    /// missing model store as a side effect of deleting an unrelated cached model.
    static func withStoreLocks<T>(_ stores: [String], perform: () throws -> T) throws -> T {
        var locks: [Int32] = []
        defer { for fd in locks { close(fd) } }
        for root in Set(stores).sorted() {
            let fd = open("\(root)/.install.lock", O_RDWR | O_CREAT | O_NOFOLLOW, 0o644)
            if fd < 0 && errno == ENOENT { continue }
            guard fd >= 0 else { throw DeleteError.failed("Can’t open the install lock for \(root).") }
            locks.append(fd)
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                throw DeleteError.failed("A model installation is in progress. Try again when it finishes.")
            }
        }
        return try perform()
    }

    /// Limit deletion to the files in the confirmed plan. A repo can also contain
    /// projectors, checkpoints, or files managed by a different application.
    static func removeHubBlobs(_ blobs: Set<String>) throws {
        let fm = FileManager.default
        let hub = AppDelegate.hfHubDir
        let cache = URL(fileURLWithPath: hub).resolvingSymlinksInPath()
        let live = Set(assemblyBlobs().values.flatMap { $0 })
        guard live.isDisjoint(with: blobs) else {
            throw DeleteError.failed("Another installation now uses these files. Refresh the Library and try again.")
        }
        var byRepo: [String: Set<String>] = [:]
        for path in blobs {
            let file = URL(fileURLWithPath: path)
            let parent = file.deletingLastPathComponent()
            let repo = parent.deletingLastPathComponent()
            guard parent.lastPathComponent == "blobs", repo.lastPathComponent.hasPrefix("models--"),
                  repo.deletingLastPathComponent().resolvingSymlinksInPath().path == cache.path,
                  repo.resolvingSymlinksInPath().deletingLastPathComponent().path == cache.path,
                  parent.resolvingSymlinksInPath().path == repo.resolvingSymlinksInPath().appendingPathComponent("blobs").path,
                  try fm.attributesOfItem(atPath: path)[.type] as? FileAttributeType == .typeRegular else {
                throw DeleteError.failed("The cache changed. Refresh the Library before deleting this model.")
            }
            byRepo[repo.path, default: []].insert(path)
        }
        for (dir, paths) in byRepo {
            let snapshots = "\(dir)/snapshots"
            let links = hubFiles(repoDir: dir).filter { paths.contains($0.blob) }
            let base = URL(fileURLWithPath: dir).resolvingSymlinksInPath().appendingPathComponent("snapshots").path
            for link in links {
                let parent = URL(fileURLWithPath: link.link).deletingLastPathComponent().resolvingSymlinksInPath().path
                guard link.link.hasPrefix(snapshots + "/"), parent.hasPrefix(base + "/") else {
                    throw DeleteError.failed("Unexpected snapshot location. No files outside the cache will be removed.")
                }
            }
            for link in links { try fm.removeItem(atPath: link.link) }
            for path in paths { try fm.removeItem(atPath: path) }
            // rmdir, unlike removeItem, cannot delete an unexpected file or a new download.
            let folders = Set(links.map { ($0.link as NSString).deletingLastPathComponent })
            for folder in folders { _ = rmdir(folder) }
            _ = rmdir(snapshots)
            _ = rmdir("\(dir)/blobs")
            _ = rmdir(dir)
        }
    }
}

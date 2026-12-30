import Foundation

/// Recheck ownership under both stores' locks. Checking only the number of installs
/// or their total size misses a replacement with another model of the same size.
struct StoreRemoval: Equatable {
    let links: [String: String]
    let prepared: [String: Double]

    init(installs: [LibraryInstance], entries: [LibraryScanner.PreparedEntry]) {
        var targets: [String: String] = [:]
        for install in installs {
            for link in install.links { targets[link] = install.id + "|" + install.ref }
        }
        links = targets
        prepared = Dictionary(entries.map { ($0.dir, $0.bytes) }, uniquingKeysWith: max)
    }

    func validate(installs: [LibraryInstance], entries: [LibraryScanner.PreparedEntry]) throws {
        guard self == StoreRemoval(installs: installs, entries: entries) else {
            throw ModelOperationError("The model store changed. Review the removal again.")
        }
    }
}

extension LibraryScanner {
    static func checkRuntimeReferences(_ targets: [LibraryInstance], file: RuntimeProfiles) throws {
        let profiles = try file.read()
        for profile in profiles where profile.isLocal {
            if let value = profile.model, targets.contains(where: { $0.references(value) }) {
                throw ModelOperationError("Used by server profile “\(profile.id)”. Reload the server profiles first.")
            }
        }
    }

    static func verifySharedFiles(targets: [LibraryInstance], removing files: Set<String>) throws {
        let removing = Set(targets.compactMap(\.assembly))
        let assemblies = assemblyBlobs()
        for target in targets where target.backend == .splash {
            let expected = Set(target.files.keys.filter { !$0.hasPrefix(splashWeightCache + "/") })
            guard let assembly = target.assembly, assemblies[assembly] == expected else {
                throw ModelOperationError("The model’s files changed. Refresh the Library before deleting it.")
            }
        }
        guard assemblies.allSatisfy({ removing.contains($0.key) || $0.value.isDisjoint(with: files) }) else {
            throw ModelOperationError("Another installation now uses these files. Review the deletion again.")
        }
    }
}

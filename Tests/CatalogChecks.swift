import Foundation

/// Filesystem-only fixtures: never inspect the caller's installed applications,
/// execute a fixture, or contact a service.
enum CatalogChecks {
    static func run(home: String) throws {
        let fm = FileManager.default
        let root = home + "/catalog-checks-" + UUID().uuidString
        try fm.createDirectory(atPath: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(atPath: root) }

        let ids = RuntimeCatalog.all.map(\.id)
        try require(Set(ids) == Set(RuntimeID.allCases) && ids.count == RuntimeID.allCases.count,
                    "A runtime is missing or listed more than once")
        let basalt = RuntimeCatalog.descriptor(.basalt)
        try require(basalt.minimumMacOS == 27 && basalt.family == .managed && basalt.homepage == "https://github.com/goodmai/basalt",
                    "Basalt must refer to the macOS 27 goodmai product")
        try require(!basalt.actions.contains(.unload) && basalt.actions.contains(.load), "Basalt has no native unload API")
        try require(RuntimeCatalog.descriptor(.strata).actions.contains(.currentModel), "Strata telemetry can identify its current model")
        let mlxServe = RuntimeCatalog.descriptor(.mlxServe)
        try require(mlxServe.family == .managed && mlxServe.homepage == "https://github.com/ddalcu/mlx-serve" &&
                    mlxServe.executables == ["mlx-serve"] &&
                    mlxServe.actions == [.discover, .health, .listModels, .start, .stop],
                    "MLX-Serve must offer only owned process management and compatible monitoring")
        try require(RuntimeCatalog.descriptor(.strata).family == .monitored &&
                    [RuntimeID.llamaSwap, .llamactl].allSatisfy { RuntimeCatalog.descriptor($0).family == .router },
                    "MLX-Serve management must not broaden Strata or router ownership")
        for id in [RuntimeID.lmStudio, .llmster] {
            let actions = RuntimeCatalog.descriptor(id).actions
            try require(actions.contains(.load) && actions.contains(.unload) && !actions.contains(.stop),
                        "LM Studio actions must not imply daemon ownership")
        }
        let mutation: Set<RuntimeAction> = [.start, .stop, .load, .unload, .download, .deleteModel, .install, .update, .uninstall]
        for descriptor in RuntimeCatalog.all where descriptor.family == .router ||
            (descriptor.family == .monitored && ![RuntimeID.lmStudio, .llmster].contains(descriptor.id)) {
            try require(descriptor.actions.isDisjoint(with: mutation), "A monitored runtime advertises mutating actions")
        }
        try require(RuntimeCatalog.descriptor(.openAI).actions == [.health, .listModels], "Generic endpoints are read-only")

        func scenario(_ name: String, _ body: (String) throws -> Void) throws {
            let path = root + "/" + name
            try fm.createDirectory(atPath: path, withIntermediateDirectories: false)
            try body(path)
        }

        try scenario("positive-evidence") { home in
            try executable(home + "/.local/bin/vllm")
            try executable(home + "/.local/bin/docker")
            try executable(home + "/.lmstudio/bin/lms")
            try executable(home + "/Downloads/omlx")
            try fm.createDirectory(atPath: home + "/.local/bin/basalt", withIntermediateDirectories: true)
            try file(home + "/.local/bin/strata", "not executable")
            try fm.createSymbolicLink(atPath: home + "/.local/bin/llama-server", withDestinationPath: home + "/missing")
            try fm.createDirectory(atPath: home + "/Applications/Jan.app", withIntermediateDirectories: true)
            let found = RuntimeCatalog.discover(home: home, applications: [], bins: [])
            try require(found.count == 1 && found[0].engine == .lmStudio && !found[0].path.hasSuffix(".app"),
                        "Shared clients, directories, broken links and unrelated folders must not imply installed servers")
            try require(found[0].version == nil, "An unversioned CLI must remain unversioned")
            try require(!fm.fileExists(atPath: home + "/.lmstudio/bin/lms.invoked"), "Discovery executed the CLI")
        }

        try scenario("monitor-only") { home in
            try executable(home + "/.cargo/bin/rmlx")
            try executable(home + "/.local/bin/litert-lm")
            try executable(home + "/.local/bin/mlc_llm")
            let paths = RuntimeCatalog.discover(home: home, applications: [], bins: [])
            try require(Set(paths.map(\.engine)) == [.rmlx, .liteRT, .mlc], "Missing locally installed compatible server")
        }

        try scenario("apps-and-clients") { home in
            let system = home + "/System Applications"
            let userApp = home + "/Applications/LM Studio.app"
            let systemApp = system + "/LM Studio.app"
            try app(userApp, version: "0.4.20", executable: "LM Studio")
            try app(systemApp, version: "0.4.21", executable: "LM Studio")
            try executable(home + "/.local/bin/lms")
            try executable(systemApp + "/Contents/Resources/lms")
            try fm.createDirectory(atPath: home + "/tools", withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: home + "/tools/lms", withDestinationPath: systemApp + "/Contents/Resources/lms")
            try fm.createSymbolicLink(atPath: home + "/App Alias", withDestinationPath: system)
            let found = RuntimeCatalog.discover(home: home, applications: [system, home + "/App Alias"], bins: [home + "/tools"])
                .filter { $0.engine == .lmStudio }
            try require(found.count == 3, "Distinct app/CLI installs were merged or a linked bundled CLI was duplicated")
            try require(found.first { $0.path == canonical(userApp) }?.version == "0.4.20" &&
                        found.first { $0.path == canonical(systemApp) }?.version == "0.4.21",
                        "App versions must come from each bundle's own metadata")
            try require(found.filter { $0.path.hasSuffix(".app") }.allSatisfy { $0.executable?.contains("/Contents/MacOS/") == true },
                        "The app and CLI were confused")
        }

        try scenario("symlinks-and-multiple-bins") { home in
            let first = home + "/.local/bin/basalt"
            let second = home + "/tools/basalt"
            try executable(first)
            try executable(second)
            try fm.createDirectory(atPath: home + "/alternate", withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: home + "/alternate/Basalt", withDestinationPath: second)
            try fm.createSymbolicLink(atPath: home + "/Tools Alias", withDestinationPath: home + "/tools")
            let found = RuntimeCatalog.discover(home: home, applications: [], bins: [home + "/tools", home + "/Tools Alias", home + "/alternate"])
                .filter { $0.engine == .basalt }
            try require(Set(found.map(\.path)) == Set([canonical(first), canonical(second)]) && found.count == 2,
                        "CLI discovery lost a distinct installation or duplicated a symlink")
            try require(!fm.fileExists(atPath: first + ".invoked") && !fm.fileExists(atPath: second + ".invoked"),
                        "Discovery must not run even a known executable")
        }

        try scenario("homebrew-packages") { home in
            let package = home + "/brew/Cellar/llama.cpp/9000_2"
            try executable(package + "/bin/llama-server")
            try executable(package + "/bin/llama-cli")
            try json(package + "/INSTALL_RECEIPT.json", ["source": ["tap": "homebrew/core"]])
            try fm.createDirectory(atPath: home + "/brew/bin", withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: home + "/brew/bin/llama-server", withDestinationPath: package + "/bin/llama-server")
            try fm.createSymbolicLink(atPath: home + "/brew/bin/llama-cli", withDestinationPath: package + "/bin/llama-cli")
            try executable(home + "/.local/bin/llama-server")
            let found = RuntimeCatalog.discover(home: home, applications: [], bins: [home + "/brew/bin"])
                .filter { $0.engine == .llamaCPP }
            try require(found.count == 2, "One Homebrew package's tools should not become multiple installs")
            try require(found.first { $0.path == canonical(package) }?.version == "9000_2", "Homebrew package version was lost")
            try require(found.first { $0.path == canonical(package) }?.executable == canonical(package + "/bin/llama-server"),
                        "The launchable server must be preferred to the interactive CLI")
        }

        try scenario("configured-installs") { home in
            let mlx = home + "/custom-env", checkout = home + "/fork"
            try executable(mlx + "/bin/mlx_lm.server")
            try distribution(mlx, name: "mlx_lm", version: "0.32.2")
            try executable(checkout + "/splish")
            try file(checkout + "/install/launcher.py", "")
            try file(checkout + "/.git/HEAD", "ref: refs/heads/m5\n")
            try file(checkout + "/.git/refs/heads/m5", String(repeating: "b", count: 40))
            try executable(home + "/.local/bin/splash")
            try file(home + "/.local/bin/splash", "#!/bin/sh\nexec python3 \"$HOME/splash-1/install/launcher.py\"\n")
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home + "/.local/bin/splash")
            try json(home + "/splash-1/release.json", ["version":"1.8.1"])
            let found = RuntimeCatalog.discover(home: home, applications: [], bins: [], mlxBinDir: mlx + "/bin", splishRoot: checkout)
            try require(found.count == 3 && found.first { $0.engine == .mlx }?.version == "0.32.2", "Configured environment missing")
            try require(found.first { $0.engine == .splish }?.version == "bbbbbbb", "Configured checkout missing")
            try require(found.first { $0.engine == .splash }?.version == "1.8.1", "Splash wrapper and release must resolve to one install")
        }

        try scenario("portable-versions") { home in
            let folder = home + "/.local/share/local-ai-manager/engines/basalt/0.25.0"
            try executable(folder + "/basalt")
            try json(folder + "/release.json", ["engine": "basalt", "version": "0.25.0"])
            try fm.createDirectory(atPath: home + "/.local/bin", withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: home + "/.local/bin/basalt", withDestinationPath: folder + "/basalt")
            let result = RuntimeCatalog.discover(home: home, applications: [], bins: [])
            try require(result.first?.version == "0.25.0" && result.first?.executable == canonical(folder + "/basalt"), "Portable version or binary missing")
        }

        try scenario("python-environments") { home in
            let mlx = home + "/.venv-mlx"
            try executable(mlx + "/bin/mlx_lm.server")
            try executable(mlx + "/bin/mlx_vlm.server")
            try distribution(mlx, name: "mlx_lm", version: "0.31.0")
            try distribution(mlx, name: "mlx_vlm", version: "0.7.0")
            let plugin = home + "/.local/share/uv/tools/vllm-metal"
            try executable(plugin + "/bin/vllm")
            try distribution(plugin, name: "vllm_metal", version: "0.35.0")
            let generic = home + "/.venv"
            try executable(generic + "/bin/vllm")
            try distribution(generic, name: "sglang", version: "0.6.1")
            let rapid = home + "/.rapid-mlx"
            try executable(rapid + "/bin/rapid-mlx")
            try distribution(rapid, name: "rapid_mlx", version: "1.2.4")
            let found = RuntimeCatalog.discover(home: home, applications: [], bins: [])
            let mlxFound = found.filter { $0.engine == .mlx }
            try require(mlxFound.count == 1 && mlxFound[0].version == "0.31.0" && mlxFound[0].path == canonical(mlx),
                        "MLX package versions or environment deduplication are wrong")
            let metal = found.filter { $0.engine == .vllmMetal }
            try require(metal.count == 1 && metal[0].path == canonical(plugin) && metal[0].version == "0.35.0" &&
                        metal[0].executable == canonical(plugin + "/bin/vllm"), "A generic vllm binary must not imply the Metal plugin")
            let sglang = found.filter { $0.engine == .sglang }
            try require(sglang.count == 1 && sglang[0].version == "0.6.1" && sglang[0].executable == nil,
                        "A Python-only package should be inventoried without inventing a CLI")
            try require(found.first { $0.engine == .rapidMLX }?.version == "1.2.4", "The vendor Rapid-MLX environment was missed")
        }

        try scenario("strata-independent-components") { home in
            let desktop = home + "/Applications/Strata.app"
            try app(desktop, version: "0.2.44", executable: "Strata")
            try executable(home + "/.local/bin/strata")
            let components = home + "/.local/share/strata/components"
            let control = components + "/control/0.1.96"
            try fm.createDirectory(atPath: control + "/strata_control", withIntermediateDirectories: true)
            try file(control + "/VERSION", "0.1.96\n")
            let engine = components + "/engine/0.1.93-macos-arm64-metal"
            try executable(engine + "/strata")
            try json(engine + "/engine-component.json", ["schema_version": 2, "id": "strata-engine", "version": "0.1.93",
                     "platform": "macos-arm64", "backend": "metal", "entrypoint": "strata"])
            let old = components + "/engine/0.1.92-macos-arm64-metal"
            try executable(old + "/strata")
            try json(old + "/engine-component.json", ["id": "strata-engine", "version": "0.1.92", "platform": "macos-arm64",
                     "backend": "metal", "entrypoint": "../../../../outside"])
            let found = RuntimeCatalog.discover(home: home, applications: [], bins: []).filter { $0.engine == .strata }
            try require(found.first { $0.path == canonical(desktop) }?.version == "0.2.44", "The desktop version was replaced by the engine's")
            try require(found.first { $0.path == canonical(control) }?.version == "0.1.96", "Control's independent version was lost")
            try require(found.first { $0.path == canonical(engine) }?.version == "0.1.93", "The Metal component version was lost")
            try require(found.first { $0.path == canonical(home + "/.local/bin/strata") }?.version == nil,
                        "The desktop version must not be assigned to an unversioned CLI")
            try require(found.first { $0.path == canonical(old) }?.executable == nil, "A manifest entrypoint escaped its component root")
        }

        try scenario("daemon-and-npm-metadata") { home in
            try executable(home + "/.lmstudio/llmster/0.1.6-1/llmster")
            try executable(home + "/.lmstudio/llmster/0.1.5-1/llmster")
            let package = home + "/npm/lib/node_modules/@gpustack/genie"
            try executable(package + "/bin/genie")
            try json(package + "/package.json", ["name": "@gpustack/genie", "version": "1.0.7"])
            try fm.createDirectory(atPath: home + "/.local/bin", withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: home + "/.local/bin/genie", withDestinationPath: package + "/bin/genie")
            try executable(home + "/.local/bin/ds4-server")
            let found = RuntimeCatalog.discover(home: home, applications: [], bins: [])
            try require(found.filter { $0.engine == .llmster }.count == 2, "Side-by-side daemon releases were collapsed or missed")
            try require(found.first { $0.engine == .genie }?.version == "1.0.7", "The official npm package's version was missed")
            try require(found.contains { $0.engine == .ds4 }, "The DS4 server executable was missed")
        }

        try scenario("untrusted-app-metadata") { home in
            let path = home + "/Applications/oMLX.app"
            try fm.createDirectory(atPath: path + "/Contents", withIntermediateDirectories: true)
            let info: [String: String] = ["CFBundleVersion": "71", "CFBundleExecutable": "../../outside"]
            let data = try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
            try data.write(to: URL(fileURLWithPath: path + "/Contents/Info.plist"))
            let found = RuntimeCatalog.discover(home: home, applications: [], bins: []).filter { $0.engine == .omlx }
            try require(found.count == 1 && found[0].version == "71" && found[0].executable == nil,
                        "Bundle version fallback or executable path confinement is wrong")
        }
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw RuntimeError("Catalog: " + message) }
    }

    private static func file(_ path: String, _ contents: String) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: URL(fileURLWithPath: path))
    }

    private static func executable(_ path: String) throws {
        // If a future scanner starts invoking binaries for their versions, leave
        // detectable evidence without interpolating any fixture path into a shell.
        try file(path, "#!/bin/sh\nprintf invoked > \"${0}.invoked\"\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    }

    private static func app(_ path: String, version: String, executable name: String) throws {
        try executable(path + "/Contents/MacOS/" + name)
        let data = try PropertyListSerialization.data(fromPropertyList: ["CFBundleShortVersionString": version,
            "CFBundleExecutable": name], format: .xml, options: 0)
        try data.write(to: URL(fileURLWithPath: path + "/Contents/Info.plist"))
    }

    private static func json(_ path: String, _ value: [String: Any]) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]).write(to: URL(fileURLWithPath: path))
    }

    private static func distribution(_ prefix: String, name: String, version: String) throws {
        try file(prefix + "/lib/python3.13/site-packages/\(name)-\(version).dist-info/METADATA",
                 "Metadata-Version: 2.1\nName: \(name)\nVersion: \(version)\n")
    }

    private static func canonical(_ path: String) -> String {
        (path as NSString).resolvingSymlinksInPath
    }
}

import Foundation

/// Passive, per-checkpoint policy selection. Live admission remains the launcher's job.
struct AgentRanking: Sendable {
    private let winners: [URL: [AgentPreset: BenchmarkRecommendation.Option]]

    static func discover() async throws -> AgentRanking {
        let records = try BenchmarkHistory(directory: URL(fileURLWithPath: AppPaths.stateDir)).read().filter {
            BenchmarkRecommendation.Workload.coding.includes($0.conditions.suite)
        }
        let inventory = try await BenchmarkInventory.discover(records)
        return try Self(records: records, inventory: inventory,
                        system: cleanMemory(ProcessInfo.processInfo.physicalMemory),
                        machine: BenchmarkCommand.machine(), os: ProcessInfo.processInfo.operatingSystemVersionString)
    }

    /// Deterministic fixtures can supply history, inventory and hardware without discovery.
    /// Only physical RAM is used: a resident server or transient pressure cannot rewrite
    /// the persistent catalog. The normal reserve still excludes impossible policies.
    init(records: [BenchmarkRecord], inventory: BenchmarkInventory, system: BenchmarkResources,
         machine: String, os: String) throws {
        let request = try BenchmarkRecommendation.Request("coding", options: ["--prefer": "neutral"])
        let report = try BenchmarkRecommendation.rank(request, records: records, inventory: inventory,
                                                       system: Self.cleanMemory(system.physicalBytes), machine: machine, os: os)
        let choices = report.recommendation.map { [$0] + report.alternatives } ?? []
        let runs = Dictionary(grouping: records.filter { request.workload.includes($0.conditions.suite) },
                              by: BenchmarkRecommendation.Configuration.init)
        var perDigest: [String: [AgentPreset: BenchmarkRecommendation.Option]] = [:]
        for (digest, options) in Dictionary(grouping: choices, by: { $0.configuration.modelSHA256 }) {
            try Task.checkCancellation()
            // rank already enforces verified installed builds, exact Mac/OS/RAM,
            // Swift AND Python in every round, shared prefix and supported engines.
            let scores = Dictionary(uniqueKeysWithValues: options.map {
                ($0.configuration, QualityScore($0, runs: runs[$0.configuration] ?? []))
            })
            func best(_ precedes: (BenchmarkRecommendation.Option, BenchmarkRecommendation.Option) -> Bool)
                -> BenchmarkRecommendation.Option? {
                options.reduce(nil) { winner, option in
                    guard let winner else { return option }
                    return precedes(option, winner) ? option : winner
                }
            }
            let policies: [AgentPreset: BenchmarkRecommendation.Option?] = [
                .performance: best { Self.faster($0, $1) },
                .memory: best {
                    let a = $0.requiredBytes ?? .max, b = $1.requiredBytes ?? .max
                    return a != b ? a < b : Self.faster($0, $1)
                },
                .quality: best {
                    let a = scores[$0.configuration]!, b = scores[$1.configuration]!
                    if a.breadth != b.breadth { return a.breadth > b.breadth }
                    if a.reliability != b.reliability { return a.reliability > b.reliability }
                    if a.rounds != b.rounds { return a.rounds > b.rounds }
                    return Self.faster($0, $1)
                }
            ]
            perDigest[digest] = policies.compactMapValues { $0 }
        }

        // Names and tags never join measurements to a checkpoint. Resolve aliases to
        // the inventory's verified digest; a conflicting identity is not evidence.
        var identities: [URL: Set<String>] = [:]
        for (digest, assets) in inventory.models {
            for asset in assets where !asset.directory {
                identities[Self.resolved(asset.selection.source), default: []].insert(digest)
            }
        }
        var winners: [URL: [AgentPreset: BenchmarkRecommendation.Option]] = [:]
        for (source, digests) in identities where digests.count == 1 {
            if let digest = digests.first, let policies = perDigest[digest] { winners[source] = policies }
        }
        self.winners = winners
    }

    func winner(source: URL, preset: AgentPreset) -> BenchmarkRecommendation.Option? {
        guard preset != .custom, source.isFileURL else { return nil }
        return winners[Self.resolved(source)]?[preset]
    }

    static func explanation(preset: AgentPreset) -> String {
        switch preset {
        case .performance: return "Fastest measured Swift and Python round for this checkpoint."
        case .memory: return "Least required memory, including measured peaks, then fastest coding round."
        case .quality:
            return "Most additional fully passing tools, intelligence and quality tasks; then check reliability, repeated passing rounds, and coding time. Unmeasured tasks earn no credit."
        case .custom: return "Custom settings do not select a benchmark policy."
        }
    }

    private static func cleanMemory(_ bytes: UInt64) -> BenchmarkResources {
        BenchmarkResources(physicalBytes: bytes, reclaimableEstimate: bytes, swapBytes: 0, pressure: 1, thermal: 0)
    }

    private static func resolved(_ source: URL) -> URL {
        source.standardizedFileURL.resolvingSymlinksInPath()
    }

    private static func faster(_ a: BenchmarkRecommendation.Option, _ b: BenchmarkRecommendation.Option) -> Bool {
        let lhs = a.evidence.medianRoundMS ?? .infinity, rhs = b.evidence.medianRoundMS ?? .infinity
        return lhs < rhs
    }

    private struct QualityScore {
        let breadth: Int
        let reliability: Double
        let rounds: Int

        init(_ option: BenchmarkRecommendation.Option, runs: [BenchmarkRecord]) {
            var breadth = 0, passed = option.evidence.passed, expected = option.evidence.expected
            var rounds = option.evidence.rounds
            let additional: [(BenchmarkRecommendation.Workload, [String])] = [
                (.tools, ["tools"]), (.chat, ["conversation"]),
                (.business, ["invoiceSchema", "invoiceNL", "documentNL"]),
                (.reasoning, IntelligenceSuite.reasoning), (.multilingual, IntelligenceSuite.languages)
            ]
            for (workload, tasks) in additional {
                let eligible = runs.filter { workload.includes($0.conditions.suite) }
                for task in tasks where eligible.contains(where: { $0.quality?.contains(where: { $0.task == task }) == true }) {
                    let evidence = BenchmarkRecommendation.Evidence(.init(agentTask: task, workload: workload), runs: eligible)
                    passed += evidence.passed
                    expected += evidence.expected
                    if evidence.problems.isEmpty, evidence.expected > 0 {
                        breadth += 1
                        rounds += evidence.rounds
                    }
                }
            }
            self.breadth = breadth
            reliability = expected > 0 ? Double(passed) / Double(expected) : 0
            self.rounds = rounds
        }
    }
}

private extension BenchmarkRecommendation.Request {
    /// Use the shared evidence validator for each optional task independently.
    init(agentTask: String, workload: BenchmarkRecommendation.Workload) {
        self.workload = workload
        context = 2048
        priority = .speed
        preference = .neutral
        tasks = [agentTask]
        engine = nil
        modelSHA256 = nil
    }
}

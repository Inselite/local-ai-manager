import AppKit
import Foundation
import Darwin
import QuartzCore
import ScreenCaptureKit
import CryptoKit
import ServiceManagement

// Local AI Manager — menu bar app to run, find and clean up local LLMs (Ollama, MLX, Splash).
// macOS 26 Liquid Glass style: NSGlassEffectView popover, Activity-Monitor-style
// scrolling memory-pressure graph, per-model RAM rows with eject controls.
//
// Data sources:
//  - host_statistics64 + VM_SWAPUSAGE: RAM breakdown (app/wired/compressed/free/swap)
//  - kern.memorystatus_vm_pressure_level: system memory pressure (1 normal, 2 warning, else critical)
//  - Ollama /api/ps, /api/tags, /api/generate {keep_alive}: loaded models, unload/load/flush
//  - ps + <state dir>/mlx_servers.json: MLX server processes (start/stop/RSS)

/// Where the app keeps its own files. Moved once from the app's former folder.
enum AppPaths {
    // Foundation can ignore HOME on macOS; honor it for portable paths and scratch-home checks.
    static let home = ProcessInfo.processInfo.environment["HOME"].flatMap { $0.isEmpty ? nil : $0 }
        ?? NSHomeDirectory()

    static func expand(_ path: String) -> String {
        if path == "~" { return home }
        if path.hasPrefix("~/") { return home + path.dropFirst() }
        return NSString(string: path).expandingTildeInPath
    }

    static func shellQuote(_ argument: String) -> String {
        "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static let stateDir: String = {
        let fm = FileManager.default
        let dir = AppPaths.expand("~/Library/Application Support/Local AI Manager")
        if CommandLine.arguments.contains("--dump-runtimes") || CommandLine.arguments.dropFirst().first == "--benchmark" { return dir }
        let legacy = AppPaths.expand("~/.llmpanel")
        if !fm.fileExists(atPath: dir) && fm.fileExists(atPath: legacy) {
            try? fm.moveItem(atPath: legacy, toPath: dir)
        }
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }()
    static let agentPrefix = "io.github.inselite.LocalAIManager"
    static let logPrefix = "/tmp/local-ai-manager"

    /// First existing executable among the usual install locations.
    static func firstExecutable(_ candidates: [String]) -> String? {
        candidates.map { AppPaths.expand($0) }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func flag(_ flag: String, in args: [String]) -> String? {
        if let i = args.firstIndex(of: flag), i + 1 < args.count { return args[i + 1] }
        return args.first { $0.hasPrefix(flag + "=") }.map { String($0.dropFirst(flag.count + 1)) }
    }

    /// Read launchd's executable and argv without depending on its label or plist filename.
    static func agentCommand(_ plist: [String: Any]) -> (exe: String, args: [String])? {
        let argv = plist["ProgramArguments"] as? [String] ?? []
        guard let program = plist["Program"] as? String ?? argv.first else { return nil }
        var exe = AppPaths.expand(program)
        var args = Array(argv.dropFirst())
        if (exe as NSString).lastPathComponent == "env" {
            // The common `env splash serve …` form, including environment assignments.
            while let first = args.first, first.contains("=") && !first.hasPrefix("--") { args.removeFirst() }
            guard let command = args.first else { return nil }
            exe = AppPaths.expand(command)
            args.removeFirst()
        }
        return (exe, args)
    }

    static func userAgents() -> [(path: String, label: String, plist: [String: Any])] {
        let dir = AppPaths.expand("~/Library/LaunchAgents")
        return ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).sorted().compactMap { file in
            guard file.hasSuffix(".plist") else { return nil }
            let path = (dir as NSString).appendingPathComponent(file)
            guard let data = FileManager.default.contents(atPath: path),
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let label = plist["Label"] as? String else { return nil }
            return (path, label, plist)
        }
    }

    static var hasAppLoginAgent: Bool {
        userAgents().contains { agent in
            guard let command = agentCommand(agent.plist) else { return false }
            return (command.exe as NSString).lastPathComponent == "LocalAIManager"
        }
    }

    static func port(_ key: String, fallback: Int) -> Int {
        let value = UserDefaults.standard.integer(forKey: key)
        return (1...65535).contains(value) ? value : fallback
    }
}

// MARK: - Data models

struct OllamaLoaded {
    let name: String
    let sizeGB: Double
    let contextLength: Int?
    let expiresAt: Date?
}

/// What a running request's numbers looked like once it finished, kept on the row afterwards
/// so prefix-cache reuse (or the lack of it) is visible from one turn to the next.
struct RequestStats {
    var promptTokens = 0
    var cachedTokens = 0
    var outputTokens = 0
    var prefillSeconds: Double?      // ≈ TTFT for a local server: the wait before the first token
    var decodeRate: Double?          // output tokens/s
    var at = Date()
}

/// Live activity for one loaded model: an in-flight prefill/decode, or the last request it served.
struct ModelActivity {
    enum Phase { case prefill, decode }
    var phase: Phase = .prefill
    var fraction: Double?            // 0…1 while prefilling; nil = busy but no usable percentage
    var processed: Int?              // tokens read (prefill) or generated (decode)
    var total: Int?                  // prompt tokens
    var contextTokens: Int?          // the model's context window, for "202K / 262K"
    var rate: Double?                // tokens/s
    var elapsed: Double?             // seconds since the request started
    var cacheReused: Double?         // 0…1 of the prompt matched the prefix cache
    var truncated = false            // Ollama: the conversation was cut to fit the context
    var live = true                  // false once the request ended
    var updated = Date()
    var last: RequestStats?          // the previous completed request

    /// Seconds left, from the current rate; nil when there is nothing to extrapolate.
    var eta: Double? {
        guard live, phase == .prefill, let f = fraction, f > 0.01, f < 0.999,
              let e = elapsed else { return nil }
        let left = e * (1 - f) / f
        return left.isFinite && left > 0 ? left : nil
    }
}

/// The extra numbers Splash's `/status` carries that are worth a tooltip line.
struct SplashMetrics {
    var prefillRate: Double?         // tokens/s, average over recent prefill work
    var decodeRate: Double?          // tokens/s, average over recent decode work
    var ttftP50: Double?             // ms
    var ttftP95: Double?             // ms
    var itlP50: Double?              // ms
    var itlP95: Double?              // ms
    var draftAcceptance: Double?     // 0…1 speculative-decoding acceptance
    var cacheHits: Int?
    var cacheReusedTokens: Int?
    var cacheColdMisses: Int?
    var memoryPressure: String?      // normal / warning / critical
    var thermal: String?             // nominal / fair / serious / critical
    var queued: Int?
    var oldestWaitMs: Double?        // a request stuck waiting for memory
    var uptime: Double?              // seconds since the engine started
}

/// Incremental reader for a log that is appended to. Keeps a byte offset and the trailing
/// partial line, and seeds from the last `seedBytes` on first read or after a rotation.
struct LogTail {
    var offset: UInt64 = 0
    var carry = ""
    var seeded = false

    mutating func newLines(path: String, seedBytes: UInt64 = 262_144) -> [String] {
        guard let fh = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? fh.close() }
        let size = (try? fh.seekToEnd()) ?? 0
        if !seeded || size < offset {         // first read, or the file was rotated/truncated
            offset = size > seedBytes ? size - seedBytes : 0
            carry = ""
            seeded = true
        }
        guard size > offset else { return [] }
        try? fh.seek(toOffset: offset)
        guard let data = try? fh.readToEnd() else { return [] }
        offset = size
        let text = carry + (String(data: data, encoding: .utf8) ?? "")
        var lines = text.components(separatedBy: "\n")
        carry = lines.popLast() ?? ""          // keep the unfinished tail for the next read
        return lines
    }
}

/// One llama.cpp slot inside Ollama's shared server log. Ollama runs one runner per model, and a
/// model can have several slots (`OLLAMA_NUM_PARALLEL`), so state is keyed by slot id.
struct OllamaSlot {
    var task = -1
    var contextTokens: Int?
    var total: Int?
    var processed: Int?
    var fraction: Double?
    var rate: Double?
    var elapsed: Double?
    var prefillSeconds: Double?
    var phase: ModelActivity.Phase = .prefill
    var generated: Int?
    var decodeRate: Double?
    var cacheReused: Double?
    var truncated = false
    var live = false
    var updated = Date.distantPast
    var last: RequestStats?
}

struct MlxServerState {
    var name: String
    var port: Int
    var binary: String
    var args: [String]
    var running: Bool = false
    var pid: Int? = nil
    var rssGB: Double = 0
    var weightsGB: Double = 0
    var keepRunning: Bool = false
    var configured: Bool = true
    var activity: ModelActivity? = nil
    var panel = false                 // the panel's own slot, rewritten when a model is picked
    /// Snapshot path passed to --model (used to tell which cached models are already served).
    var modelPath: String? { AppPaths.flag("--model", in: args) }
}

/// An MLX model already in the Hugging Face cache that one of the venv's servers can run.
struct MlxCachedModel {
    let repo: String
    let path: String                  // snapshot directory
    let server: String                // "mlx_lm.server" or "mlx_vlm.server"
    let sizeGB: Double
}

struct SplashServerState {
    var port: Int
    var label: String? = nil          // LaunchAgent for this server; nil = ad-hoc `splash serve`
    var agentModel: String? = nil     // model the LaunchAgent would start
    var logPath: String? = nil
    var running: Bool = false         // launcher or server.py process present
    var ready: Bool = false           // /status answered and reports ready
    var busy: Bool = false
    var pid: Int? = nil
    var model: String? = nil          // model actually being served
    var memGB: Double = 0             // engine's own accounting (incl. GPU + weights)
    var peakGB: Double = 0
    var contextTokens: Int? = nil
    var lastLog: String? = nil        // latest log line while starting (download/hash progress)
    var engine = "Splash"             // "Splish" for a server run from a Splish checkout
    var activity: ModelActivity? = nil
    var metrics: SplashMetrics? = nil

    var id: String { label ?? "pid:\(pid ?? 0)" }
    var configured: Bool { label != nil }
    var displayName: String { model ?? agentModel ?? engine.lowercased() }
    /// Drop the "org/" prefix for the row; the tooltip keeps the full id.
    var shortName: String { shortModelName(displayName) }
}

// MARK: Hugging Face

struct HFRepo {
    let id: String
    let downloads: Int
    let likes: Int
    let createdAt: Date?
    let format: HFFormat
}

struct HFQuant {
    let tag: String                   // e.g. "UD-Q4_K_M" — the ":VARIANT" Ollama and Splash take
    let sizeGB: Double                // summed over split parts
}

enum HFFormat: String { case gguf = "GGUF", mlx = "MLX" }

struct HFRepoDetail {
    let id: String
    let architecture: String?         // GGUF architecture, or MLX config model_type
    let contextTokens: Int?
    let quants: [HFQuant]             // MLX repos hold one quant: the whole repo
    var format: HFFormat = .gguf
    var vision = false                // MLX: config has a vision tower
}

/// A pull into Ollama, a model switch in Splash, or an MLX download + serve, shown as a progress line.
struct HFJob {
    let id = UUID()
    enum Target: String { case ollama = "Ollama", splash = "Splash", mlx = "MLX" }
    let target: Target
    let model: String
    var status: String
    var fraction: Double?             // nil = indeterminate
    var failed = false
    var done = false
    var started: Date? = nil          // Splash/MLX: when the server was asked to start
}

/// "org/model:tag" → "model:tag" for row labels; tooltips keep the full id.
func shortModelName(_ name: String) -> String {
    name.split(separator: "/").last.map(String.init) ?? name
}

struct RamSample {
    var t: Date
    var usedFrac: Double
    var llmFrac: Double
}

private func hstack() -> NSStackView {
    let s = NSStackView()
    s.orientation = .horizontal
    return s
}

final class PanelModel {
    let totalGB: Double = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824.0
    var appGB: Double = 0
    var wiredGB: Double = 0
    var compressedGB: Double = 0
    var freeGB: Double = 0
    var swapGB: Double = 0
    var pressureLevel: Int = 1

    var ollamaUp = false
    var loaded: [OllamaLoaded] = []
    /// Live per-slot activity read from Ollama's llama.cpp log, keyed by slot id.
    var ollamaSlots: [Int: ModelActivity] = [:]
    var installed: [String] = []
    var mlxServers: [MlxServerState] = []
    var splashServers: [SplashServerState] = []
    var splashInstalled: [String] = []     // "org/repo:VARIANT" already in Splash's model store
    var mlxCached: [MlxCachedModel] = []
    var splashLanguageOnly: Set<String> = []  // Splash installs made with --language-only
    var splishInstalled: Set<String> = []     // installs in the Splish checkout's own store
    var splashStoreInstalled: Set<String> = [] // installs in Splash's store
    var library: LibrarySnapshot?
    var engines: [EngineKind: EngineState] = [:]
    var enginesScannedAt: Date?
    var engineChecking = false
    var engineJobs: [EngineKind: EngineJob] = [:]
    var operationError: String?
    var deleting = false
    var pendingLoads = Set<String>()
    var pendingSplashStart: String?
    var jobs = ModelJobs()
    var reservedSplashPort: Int?
    var reservedMlxPort: Int?

    var tuningJob: String?

    func startBlocker(_ target: HFJob.Target) -> String? {
        if let tuningJob { return "\(tuningJob) — wait for it to finish." }
        if deleting { return "Wait for the model deletion to finish." }
        if jobs.active(target) != nil || (target == .splash && pendingSplashStart != nil) {
            return "Finish or cancel the \(target.rawValue) operation first."
        }
        let engines: [EngineKind]
        switch target {
        case .mlx: engines = [.mlx]
        case .splash: engines = [.splash, .splish]
        case .ollama: engines = [.ollama]
        }
        if let busy = engines.compactMap({ engineJobs[$0] }).first(where: { !$0.failed }) {
            return "Wait for \(busy.kind.rawValue) maintenance to finish."
        }
        return nil
    }

    var hfResults: [HFRepo] = []
    var hfDetail: HFRepoDetail?
    var hfSearching = false
    var hfError: String?              // the search failed or found nothing
    var hfQuery = ""                  // the query hfResults answer
    var hfDetailError: String?        // the expanded repo couldn't be read

    var history: [RamSample] = []
    let historyLimit = 150

    var usedFrac: Double {
        totalGB > 0 ? (appGB + wiredGB + compressedGB) / totalGB : 0
    }

    func recordSample() {
        history.append(RamSample(t: Date(), usedFrac: usedFrac, llmFrac: totalGB > 0 ? llmGB / totalGB : 0))
        if history.count > historyLimit {
            history.removeFirst(history.count - historyLimit)
        }
    }

    var pressureColor: NSColor {
        switch pressureLevel {
        case 1: return .systemGreen
        case 2: return .systemYellow
        default: return .systemRed
        }
    }

    var pressureText: String {
        switch pressureLevel {
        case 1: return "Normal"
        case 2: return "Warning"
        default: return "Critical"
        }
    }

    var activity = RuntimeActivity()
    var llmGB: Double { activity.memoryGB }
}

// MARK: - Memory sampling

enum MemSampler {
    static func sample(into m: PanelModel) {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(UInt32(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size))
        let host = mach_host_self()
        let kr = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        var pageSize: vm_size_t = 16384
        host_page_size(host, &pageSize)
        let ps = Double(pageSize)
        if kr == KERN_SUCCESS {
            let gb: (UInt64) -> Double = { Double($0) * ps / 1_073_741_824.0 }
            m.appGB = gb(UInt64(stats.active_count) + UInt64(stats.inactive_count) + UInt64(stats.speculative_count))
            m.wiredGB = gb(UInt64(stats.wire_count))
            m.compressedGB = gb(UInt64(stats.compressor_page_count))
            m.freeGB = gb(UInt64(stats.free_count) + UInt64(stats.purgeable_count))
        }
        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        var mib: [Int32] = [CTL_VM, VM_SWAPUSAGE]
        if sysctl(&mib, 2, &swap, &size, nil, 0) == 0 {
            m.swapGB = Double(swap.xsu_used) / 1_073_741_824.0
        }
        var lvl: Int32 = 1
        var lvlLen = MemoryLayout<Int32>.size
        var name = Array("kern.memorystatus_vm_pressure_level".utf8CString)
        sysctlbyname(&name, &lvl, &lvlLen, nil, 0)
        m.pressureLevel = lvl <= 0 ? 1 : Int(lvl)
        m.recordSample()
    }
}

// MARK: - Graph view

/// A click anywhere on a view runs a closure.
final class ClosureClickGesture: NSClickGestureRecognizer {
    private let run: () -> Void
    init(_ run: @escaping () -> Void) {
        self.run = run
        super.init(target: nil, action: nil)
        target = self
        action = #selector(fire)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func fire() { run() }
}

final class ClosureButton: NSButton {
    var onAction: (() -> Void)?

    /// Title-only convenience. NOTE: NSButton(title:target:action:) clobbers the
    /// self-wiring done in init(frame:) — going through init(frame:) keeps
    /// target/action pointed at `fire` so onAction closures actually run.
    convenience init(title: String) {
        self.init(frame: NSRect(x: 0, y: 0, width: 40, height: 19))
        self.title = title
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        target = self
        action = #selector(fire)
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func fire() { onAction?() }
}

final class PressureGraphView: NSView {
    weak var model: PanelModel?
    /// RAM used is plotted neutrally; pressure color lives on the hero chip only.
    static let usedColor = NSColor.secondaryLabelColor
    var lineColor: NSColor = PressureGraphView.usedColor

    // Samples arrive on the app-delegate's 2 s cadence; x positions are mapped from
    // real timestamps so the graph scrolls continuously instead of jumping per tick.
    static let sampleInterval: Double = 2.0

    private var fpsTimer: Timer?
    private static var maskCache: [Int: CGImage] = [:]

    override var isFlipped: Bool { true }

    private var occlusionObserver: NSObjectProtocol?

    // A closed popover keeps its window (just ordered out), so window != nil is not
    // enough — gate the 30 fps redraw on the window actually being on screen.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let occlusionObserver {
            NotificationCenter.default.removeObserver(occlusionObserver)
            self.occlusionObserver = nil
        }
        if let window {
            occlusionObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
            ) { [weak self] _ in self?.updateAnimation() }
        }
        updateAnimation()
    }

    func updateAnimation() {
        let onScreen = (window.map { $0.isVisible && $0.occlusionState.contains(.visible) } ?? false)
            && !isHiddenOrHasHiddenAncestor
        let interval = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? Self.sampleInterval : 1.0 / 30.0
        if onScreen, fpsTimer?.timeInterval != interval {
            fpsTimer?.invalidate()
            fpsTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
                self?.needsDisplay = true
            }
            needsDisplay = true
        } else if !onScreen {
            fpsTimer?.invalidate()
            fpsTimer = nil
        }
    }

    /// Horizontal alpha mask: quick fade-in at the left edge (old data scrolling
    /// out) and a soft fade-out toward the right edge where new samples enter.
    private static func edgeMask(width: Int) -> CGImage? {
        if let cached = maskCache[width] { return cached }
        var data = [UInt8](repeating: 255, count: width)
        let fadeIn = max(6, width / 48)
        let fadeStart = Int(Double(width) * 0.93)
        for x in 0..<width {
            let a: Double
            if x < fadeIn {
                a = Double(x) / Double(fadeIn)
            } else if x >= fadeStart {
                let t = Double(x - fadeStart) / Double(width - fadeStart)
                a = 1.0 - 0.65 * t
            } else {
                a = 1.0
            }
            data[x] = UInt8(max(0, min(255, Int(a * 255.0))))
        }
        let ctx = CGContext(data: &data, width: width, height: 1, bitsPerComponent: 8,
                            bytesPerRow: width, space: nil,
                            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.alphaOnly.rawValue))
        guard let img = ctx?.makeImage() else { return nil }
        maskCache[width] = img
        return img
    }

    private func addSmooth(to path: CGMutablePath, pts: [CGPoint]) {
        guard pts.count > 1 else { return }
        if pts.count == 2 {
            path.addLine(to: pts[1])
            return
        }
        for i in 0..<(pts.count - 1) {
            let p0 = pts[max(i - 1, 0)], p1 = pts[i], p2 = pts[i + 1], p3 = pts[min(i + 2, pts.count - 1)]
            let c1 = CGPoint(x: p1.x + (p2.x - p0.x) / 6, y: p1.y + (p2.y - p0.y) / 6)
            let c2 = CGPoint(x: p2.x - (p3.x - p1.x) / 6, y: p2.y - (p3.y - p1.y) / 6)
            path.addCurve(to: p2, control1: c1, control2: c2)
        }
    }

    private func smoothPath(through pts: [CGPoint]) -> CGMutablePath {
        let path = CGMutablePath()
        guard let first = pts.first else { return path }
        path.move(to: first)
        addSmooth(to: path, pts: pts)
        return path
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let w = bounds.width, h = bounds.height
        let gutter: CGFloat = 32
        let vPad: CGFloat = 7
        let rightPad: CGFloat = 6
        let plot = CGRect(x: gutter, y: vPad, width: w - gutter - rightPad, height: h - 2 * vPad)
        guard plot.width > 20, plot.height > 20 else { return }

        ctx.saveGState()
        // keep everything inside the card's 12pt corners
        ctx.addPath(CGPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                           cornerWidth: 12, cornerHeight: 12, transform: nil))
        ctx.clip()

        // gridlines at 25 / 50 / 75 / 100 % with axis labels
        var gridYs: [(CGFloat, Double)] = []
        ctx.setLineWidth(0.5)
        NSColor.textColor.withAlphaComponent(0.08).setStroke()
        for frac in [0.25, 0.5, 0.75, 1.0] {
            let y = plot.minY + plot.height * CGFloat(1.0 - frac)
            gridYs.append((y, frac))
            ctx.move(to: CGPoint(x: plot.minX, y: y))
            ctx.addLine(to: CGPoint(x: plot.maxX, y: y))
        }
        ctx.strokePath()
        let labelAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        for (y, frac) in gridYs {
            (String(Int(frac * 100)) + "%" as NSString).draw(
                at: CGPoint(x: 4, y: y - 6.5), withAttributes: labelAttrs)
        }

        guard let model, model.history.count > 1 else {
            ctx.restoreGState()
            return
        }
        let step = plot.width / CGFloat(model.historyLimit - 1)
        let now = Date()

        func point(_ frac: Double, _ t: Date) -> CGPoint {
            // flipped coords: invert so frac 1.0 draws at the top;
            // x from real timestamps -> continuous leftward scroll
            let age = max(0, now.timeIntervalSince(t))
            let x = plot.maxX - CGFloat(age / Self.sampleInterval) * step
            return CGPoint(x: min(plot.maxX, max(plot.minX, x)),
                           y: plot.minY + plot.height * CGFloat(1.0 - min(1.0, max(0.0, frac))))
        }

        let usedPts = model.history.map { point($0.usedFrac, $0.t) }
        let llmPts = model.history.map { point($0.llmFrac, $0.t) }

        // area under the used line, filled with a vertical fade gradient
        let area = CGMutablePath()
        area.move(to: CGPoint(x: usedPts[0].x, y: plot.maxY))
        addSmooth(to: area, pts: usedPts)
        area.addLine(to: CGPoint(x: usedPts[usedPts.count - 1].x, y: plot.maxY))
        area.closeSubpath()

        ctx.saveGState()
        if let mask = Self.edgeMask(width: 512) {
            ctx.clip(to: CGRect(x: 0, y: 0, width: w, height: h), mask: mask)
        }

        ctx.saveGState()
        ctx.addPath(area)
        ctx.clip()
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let grad = CGGradient(colorsSpace: space, colors: [
            lineColor.withAlphaComponent(0.16).cgColor,
            lineColor.withAlphaComponent(0.02).cgColor,
        ] as CFArray, locations: [0, 1])
        if let grad {
            ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: h), options: [])
        }
        ctx.restoreGState()

        // LLM RAM share — dashed accent line
        ctx.addPath(smoothPath(through: llmPts))
        ctx.setStrokeColor(NSColor.controlAccentColor.withAlphaComponent(0.9).cgColor)
        ctx.setLineWidth(1.5)
        ctx.setLineCap(.round)
        ctx.setLineDash(phase: 0, lengths: [4, 3])
        ctx.strokePath()
        ctx.setLineDash(phase: 0, lengths: [])

        // system used line
        ctx.addPath(smoothPath(through: usedPts))
        ctx.setStrokeColor(lineColor.cgColor)
        ctx.setLineWidth(2.0)
        ctx.setLineJoin(.round)
        ctx.strokePath()

        ctx.restoreGState() // scroll mask

        // live dot at the newest sample — unmasked, gentle opacity pulse
        let last = usedPts[usedPts.count - 1]
        let phase = now.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.6) / 1.6
        let halo = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? 0.5 : 0.5 - 0.5 * CGFloat(cos(2 * .pi * phase))
        ctx.setFillColor(lineColor.withAlphaComponent(0.10 + 0.18 * halo).cgColor)
        ctx.fillEllipse(in: CGRect(x: last.x - 7, y: last.y - 7, width: 14, height: 14))
        ctx.setFillColor(lineColor.cgColor)
        ctx.fillEllipse(in: CGRect(x: last.x - 3, y: last.y - 3, width: 6, height: 6))

        ctx.restoreGState() // rounded clip
    }
}

// MARK: - App delegate

@MainActor
@objc final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = PanelModel()
    let automaticUpdates = AutomaticEngineUpdates()
    var canMaintainAutomatically: Bool { journal != nil && store.readError == nil && !terminatingAPI }
    var statusItem: NSStatusItem!
    var popover: NSPopover!
    private var escMonitor: Any?
    private var outsideClickMonitor: Any?
    weak var contentView: PanelContentView?
    var management: ManagementWindow?
    var packageOperation: LlamaBuild?
    var preparingModel = false
    var terminatingAPI = false
    lazy var localAPI: LocalAPIController = {
        let api = LocalAPIController(history: BenchmarkHistory(directory: URL(fileURLWithPath: AppPaths.stateDir)))
        api.changed = { [weak self, weak api] in
            guard let self, let api else { return }
            if self.terminatingAPI && api.phase == .stopped {
                self.terminatingAPI = false
                DispatchQueue.main.async { NSApp.reply(toApplicationShouldTerminate: true) }
            }
            self.pushUpdate()
        }
        return api
    }()
    private let clock = BackendClock()
    private var journal: OperationJournal?
    lazy var runtimeHub: RuntimeHub = {
        let hub = RuntimeHub(file: RuntimeProfiles(url: URL(fileURLWithPath: AppPaths.stateDir + "/runtime_servers.json")))
        hub.changed = { [weak self] in self?.pushUpdate() }
        hub.temporaryFailure = { [weak self] message in self?.model.operationError = message }
        hub.blocked = { [weak self] profile in self?.runtimeBlocker(profile) }
        hub.event = { [weak self] name, fields in self?.store.log(name, fields) }
        return hub
    }()

    // Live prefill/decode activity is read from each backend's own log/status.
    private var ollamaTail = LogTail()
    private var ollamaSlots: [Int: OllamaSlot] = [:]
    private var mlxTails: [Int: LogTail] = [:]      // by port
    private var splashTails: [String: LogTail] = [:] // by server id

    let ollamaBase: String = {
        let host = UserDefaults.standard.string(forKey: "ollamaHost")
            ?? ProcessInfo.processInfo.environment["OLLAMA_HOST"] ?? "http://127.0.0.1:11434"
        let url = host.contains("://") ? host : "http://" + host
        return url.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }()
    let store = LibraryStore()
    var sessions: [String: LiveSession] = [:]
    var panelIntents: [String: Date] = [:]     // "backend|ref" → when the panel asked to load/unload it
    let launchedAt = Date()
    var libraryScanInFlight = false
    var libraryRescanQueued = false
    var lastJobLogged: [HFJob.Target: String] = [:]
    var engineScanInFlight = false
    var engineRescanQueued = false
    var engineScanCompletions: [() -> Void] = []
    private weak var debugContent: PanelContentView?   // the `--window` panel, updated like the popover
    let mlxConfigPath = "\(AppPaths.stateDir)/mlx_servers.json"
    private var mlxFile: ServerFile { ServerFile(url: URL(fileURLWithPath: mlxConfigPath)) }
    private var scanningMlx = false
    private var mlxGeneration = 0
    private var scanningSplash = false
    private var ollamaGeneration = 0
    private var splashGeneration = 0
    private var hfSearchGeneration = 0

    fileprivate func report(_ error: String) {
        model.operationError = error
        pushUpdate()
    }

    private func canStart(_ target: HFJob.Target) -> Bool {
        if let reason = model.startBlocker(target) { report(reason); return false }
        model.operationError = nil
        return true
    }
    let launchAgentsDir = AppPaths.expand("~/Library/LaunchAgents")

    // MARK: lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        // One menu-bar item: opening the app while the login agent already runs it does nothing.
        if CommandLine.arguments.count == 1, let id = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: id).count > 1 {
            exit(0)
        }
        if CommandLine.arguments.contains("--dump-runtimes") {
            do {
                let configured = try mlxFile.entries().compactMap { $0["binary"] as? String }.first { !$0.isEmpty }
                let bin = configured.map { (AppPaths.expand($0) as NSString).deletingLastPathComponent }
                let selected = UserDefaults.standard.string(forKey: "mlxBinDir").flatMap { $0.isEmpty ? nil : AppPaths.expand($0) }
                try runtimeHub.printInventory(home: AppPaths.home, mlxBinDir: selected ?? bin, splishRoot: Self.splishRoot)
            }
            catch { FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8)); exit(1) }
            exit(0)
        }
        model.operationError = store.readError
        if !LibraryStore.readOnly {
            var recovery = OperationJournal(file: URL(fileURLWithPath: AppPaths.stateDir + "/operations.json"))
            do {
                let interrupted = try recovery.recover()
                if !interrupted.isEmpty {
                    store.log("interrupted", ["operations": interrupted])
                    model.operationError = "Interrupted: \(interrupted.joined(separator: ", ")). Check current status before retrying."
                }
                journal = recovery
            } catch {
                model.operationError = "Can’t read the operations history. No actions were replayed."
            }
        }
        loadMlxConfig()
        // Debug-only: `--dump-library` prints what the Library tab would list (read-only) and exits.
        if CommandLine.arguments.contains("--dump-library") {
            let types = mlxTypes
            let snap = LibraryScanner.scan { AppDelegate.mlxServer(types: types, modelType: $0, vision: $1) }
            let gb = { (b: Double) in String(format: "%.1f", b / 1_073_741_824) }
            for m in snap.models {
                print("\(m.name)  [\(m.instances.map(\.backend.badge).joined())]  \(gb(m.sizeBytes)) GB  key=\(m.key)")
                for i in m.instances {
                    print("    \(i.place): \(i.ref)  files=\(i.files.count)  alone-frees=\(gb(LibraryScanner.bytesFreed([i], in: snap))) GB")
                }
            }
            print("disk \(gb(snap.diskBytes)) GB · free \(gb(snap.freeBytes)) GB · stored twice \(gb(snap.duplicateBytes)) GB")
            for d in snap.duplicates {
                print("  \(d.name)  \(gb(d.bytes)) GB  ollama=\(d.ollamaNames)  hf-side=\(d.hfUsers.map(\.title))  → \(d.advice)")
            }
            exit(0)
        }
        // Debug-only: `--dump-engines` prints what the Engines tab would show, after an update check, and exits.
        if CommandLine.arguments.contains("--dump-engines") {
            var found = EngineScanner.scan(splishRoot: AppDelegate.splishRoot, mlxBinDir: mlxBinDir)
            let latest = EngineScanner.checkLatest(found)
            found = EngineScanner.scan(splishRoot: AppDelegate.splishRoot, mlxBinDir: mlxBinDir)
            for k in EngineKind.allCases {
                guard var st = found[k] else { continue }
                st.latest = latest.releases[k.rawValue] ?? st.latest
                st.latestPackages = latest.packages
                print("\(k.rawValue): installed=\(st.installed) method=\(st.method) version=\(st.version ?? "-") extra=\(st.extra ?? "-")")
                print("    root=\(st.root ?? "-") size=\(PanelContentView.formatBytes(st.bytes)) trash=\(st.trash)")
                print("    latest=\(st.latest ?? "-") behind=\(st.behind) packages=\(st.packages) update=\(st.updateText ?? "none")")
            }
            // dry run: what removing Splash or Splish would delete from the prepared-weights cache
            let gb = { (e: [LibraryScanner.PreparedEntry]) in String(format: "%d entries, %.1f GB", e.count, e.reduce(0) { $0 + $1.bytes } / 1_073_741_824) }
            print("prepared cache: \(gb(LibraryScanner.preparedEntries()))")
            print("remove Splash would delete: \(gb(LibraryScanner.preparedGoing(with: AppDelegate.splashModelsDir, lastEngine: AppDelegate.splishRoot == nil)))")
            if let root = AppDelegate.splishRoot {
                print("remove Splish would delete: \(gb(LibraryScanner.preparedGoing(with: "\(root)/install/models", lastEngine: !FileManager.default.isExecutableFile(atPath: AppDelegate.splashCLI))))")
            }
            exit(0)
        }
        loadSplashAgents()
        if !LibraryStore.readOnly { reloadRuntimeProfiles() }
        // The source installer owns login startup. Never add a second login mechanism.
        if !CommandLine.arguments.contains("--window"), AppPaths.hasAppLoginAgent,
           SMAppService.mainApp.status != .notRegistered {
            try? SMAppService.mainApp.unregister()
        }
        rescanLibrary()
        rescanEngines { [weak self] in
            if self?.enginesStale(hours: 12) == true { self?.checkEngineUpdates() }
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "memorychip", accessibilityDescription: "Local AI Manager")
        statusItem.button?.toolTip = "Local AI Manager"
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePopover)

        let content = PanelContentView(model: model, appDelegate: self)
        contentView = content

        popover = NSPopover()
        // .transient: dismisses when clicking outside the panel (telemetry
        // style). Esc also closes via the key monitor below.
        popover.behavior = .transient
        popover.contentSize = NSSize(width: PanelContentView.preferredWidth, height: content.fittedHeight)
        let vc = NSViewController()
        vc.view = content
        popover.contentViewController = vc

        // Esc is an additional way to dismiss the transient popover.
        escMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] ev in
            if ev.keyCode == 53, let popover = self?.popover, popover.isShown,
               ev.window === popover.contentViewController?.view.window {
                if self?.contentView?.cancelCurrentAction() == true { return nil }
                popover.performClose(nil)
                return nil
            }
            return ev
        }
        // Accessory menu-bar apps do not reliably receive AppKit's automatic
        // transient-popover dismissal when another app gets the click.
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            guard let self, self.popover.isShown,
                  let window = self.popover.contentViewController?.view.window,
                  !window.frame.contains(NSEvent.mouseLocation) else { return }
            self.popover.performClose(nil)
        }

        refreshAll()
        clock.start { [weak self] backgroundDue, hourly in
            guard let self else { return }
            self.refreshLight()
            let visible = self.popover.isShown || self.debugContent?.window?.isVisible == true || self.management?.visible == true
            if visible || backgroundDue {
                self.refreshOllama(); self.refreshMlx(); self.refreshSplash()
                self.runtimeHub.refresh(visible: visible)
            }
            if visible { self.contentView?.refreshVisibleTab(); self.debugContent?.refreshVisibleTab() }
            self.management?.update(tick: true)
            // hourly: look for engine updates once the last check is half a day old
            if hourly, self.enginesStale(hours: 12) { self.checkEngineUpdates() }
            if backgroundDue { self.processAutomaticUpdates() }
        }

        if CommandLine.arguments.contains("--window") {
            showDebugWindow()
            // Debug-only: `--hf-search <query>` runs a Hugging Face search for screenshots.
            if let i = CommandLine.arguments.firstIndex(of: "--hf-search"), i + 1 < CommandLine.arguments.count {
                searchHF(CommandLine.arguments[i + 1], recentOnly: true)
                (NSApp.windows.first { $0.title == "Local AI Manager" }?.contentView as? PanelContentView)?
                    .showSearchQuery(CommandLine.arguments[i + 1])
            }
            captureDebugShotIfRequested()
        }
    }

    // Debug-only: `--shot <path> [delaySeconds]` renders the debug window
    // (own-window capture, no Screen Recording permission needed) and exits.
    private func captureDebugShotIfRequested() {
        guard let i = CommandLine.arguments.firstIndex(of: "--shot"),
              i + 1 < CommandLine.arguments.count else { return }
        let path = CommandLine.arguments[i + 1]
        let delay = i + 2 < CommandLine.arguments.count
            ? (Double(CommandLine.arguments[i + 2]) ?? 6.0)
            : 6.0
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.snapshotDebugWindow(to: path)
            NSApp.terminate(nil)
        }
    }

    private final class ShotBox {
        var data: Data?
    }

    func snapshotDebugWindow(to path: String, window: NSWindow? = nil) {
        guard let win = window ?? NSApp.windows.first(where: { $0.title == "Local AI Manager" }) else { return }
        // `--hidpi`: draw the panel off-screen at 2x (README images on a 1x display). Liquid Glass
        // doesn't draw off-screen, so its contents go over a flat card of the glass's on-screen color.
        if window == nil, CommandLine.arguments.contains("--hidpi"), let content = win.contentView {
            func findGlass(_ v: NSView) -> NSGlassEffectView? {
                (v as? NSGlassEffectView) ?? v.subviews.lazy.compactMap(findGlass).first
            }
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            content.layoutSubtreeIfNeeded()
            guard let glass = findGlass(content),
                  let root = glass.subviews.first(where: { $0 is NSStackView }) else { return }
            func hiRep(_ size: NSSize) -> NSBitmapImageRep? {
                let rep = NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
                rep?.size = size
                return rep
            }
            // trim the card to the content (the window can be taller than the current tab needs)
            var frame = glass.convert(root.bounds, from: root)
            if glass.isFlipped { frame.origin.y = glass.bounds.height - frame.maxY }
            let topMargin = glass.bounds.height - frame.maxY
            let shown = (root as? NSStackView)?.arrangedSubviews.filter { !$0.isHidden } ?? []
            let used = shown.map { root.isFlipped ? $0.frame.maxY : root.bounds.height - $0.frame.minY }.max() ?? frame.height
            let size = NSSize(width: glass.bounds.width, height: topMargin + used + min(frame.minY, 12))
            frame.origin.y = size.height - topMargin - frame.height
            guard let out = hiRep(size), let inner = hiRep(root.bounds.size) else { return }
            root.cacheDisplay(in: root.bounds, to: inner)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: out)
            let dark = win.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            NSColor(white: dark ? 45 / 255 : 246 / 255, alpha: 1).setFill()
            NSBezierPath(roundedRect: NSRect(origin: .zero, size: size), xRadius: 24, yRadius: 24).fill()
            inner.draw(in: frame, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            NSGraphicsContext.restoreGraphicsState()
            try? out.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            return
        }
        let windowID = CGWindowID(win.windowNumber)
        let pxW = Int(win.frame.width * win.backingScaleFactor)
        let pxH = Int(win.frame.height * win.backingScaleFactor)
        let box = ShotBox()
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            defer { sem.signal() }
            do {
                let share = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                guard let scWin = share.windows.first(where: { $0.windowID == windowID }) else { return }
                let filter = SCContentFilter(desktopIndependentWindow: scWin)
                let cfg = SCStreamConfiguration()
                cfg.scalesToFit = false
                cfg.width = pxW
                cfg.height = pxH
                cfg.showsCursor = false
                cfg.captureResolution = .best
                let cg = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
                box.data = NSBitmapImageRep(cgImage: cg)
                    .representation(using: .png, properties: [:])
            } catch {
                FileHandle.standardError.write("SCK error: \(error)\n".data(using: .utf8)!)
            }
        }
        _ = sem.wait(timeout: .now() + 10)
        if let data = box.data {
            try? data.write(to: URL(fileURLWithPath: path))
            return
        }
        // fallback: layer render (misses some AppKit text but better than nothing)
        guard let content = win.contentView, let layer = content.layer else { return }
        content.layoutSubtreeIfNeeded()
        content.displayIfNeeded()
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(content.bounds.width * 2),
            pixelsHigh: Int(content.bounds.height * 2), bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0) else { return }
        rep.size = content.bounds.size
        guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return }
        ctx.cgContext.scaleBy(x: 2, y: 2)
        layer.render(in: ctx.cgContext)
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: path))
        }
    }

    @objc private func togglePopover() {
        guard let btn = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            contentView?.rebuild()
            popover.show(relativeTo: btn.bounds, of: btn, preferredEdge: .minY)
        }
    }

    private func showDebugWindow() {
        // Debug instances run as a regular app so the window composites normally
        // (accessory-policy windows can be starved of layer contents off-screen).
        NSApp.setActivationPolicy(.regular)
        let win = NSWindow(
            contentRect: NSRect(x: 200, y: 200, width: PanelContentView.preferredWidth, height: 600),
            styleMask: [.titled, .closable],
            backing: .buffered, defer: false
        )
        win.title = "Local AI Manager"
        win.isReleasedWhenClosed = false
        let content = PanelContentView(model: model, appDelegate: self)
        debugContent = content
        win.contentView = content
        // center on the built-in display so screencapture -R can composite it
        if let main = NSScreen.screens.first {
            let f = main.frame
            win.setFrameOrigin(NSPoint(
                x: f.midX - win.frame.width / 2,
                y: f.midY - win.frame.height / 2
            ))
        }
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: config

    private func loadMlxConfig() {
        let arr: [ServerFile.Entry]
        do { arr = try mlxFile.entries() }
        catch { model.operationError = error.localizedDescription; return }
        model.mlxServers = arr.map { d -> MlxServerState in
            let args = d["args"] as? [String] ?? []
            var weightsGB: Double = 0
            if let path = AppPaths.flag("--model", in: args) {
                let rawDir = AppPaths.expand(path)
                let dir = (rawDir as NSString).resolvingSymlinksInPath
                if let files = try? FileManager.default.contentsOfDirectory(atPath: dir) {
                    for f in files where f.hasSuffix(".safetensors") {
                        let p = (dir as NSString).appendingPathComponent(f)
                        let real = (p as NSString).resolvingSymlinksInPath
                        if let attr = try? FileManager.default.attributesOfItem(atPath: real),
                           let sz = attr[.size] as? NSNumber {
                            weightsGB += sz.doubleValue / 1_073_741_824.0
                        }
                    }
                }
            }
            return MlxServerState(
                name: d["name"] as? String ?? "server",
                port: d["port"] as? Int ?? AppPaths.flag("--port", in: args).flatMap(Int.init) ?? 8080,
                binary: AppPaths.expand(d["binary"] as? String ?? ""),
                args: args.map { $0.hasPrefix("~/") ? AppPaths.expand($0) : $0 },
                weightsGB: weightsGB,
                keepRunning: d["keep_running"] as? Bool ?? false,
                configured: true,
                panel: d["panel"] as? Bool ?? false
            )
        }
        loadMlxCached()
    }

    // MARK: refresh

    func refreshAll() {
        refreshLight()
        refreshOllama()
        refreshMlx()
        refreshSplash()
        runtimeHub.refresh(visible: true, force: true)
    }

    func refreshLight() {
        model.activity = RuntimeActivity(app: self)
        MemSampler.sample(into: model)
    }

    func refreshOllama() {
        ollamaGeneration &+= 1
        fetchOllamaPs()
        fetchOllamaTags()
        pollOllamaActivity()
    }

    func refreshMlx() {
        guard !scanningMlx else { return }
        scanningMlx = true
        let generation = mlxGeneration
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let processes = MlxProcess.discover()
            DispatchQueue.main.async {
                guard let self else { return }
                self.scanningMlx = false
                guard generation == self.mlxGeneration else { self.refreshMlx(); return }
                if let processes { self.applyMlxProcesses(processes) }
            }
        }
    }

    private func applyMlxProcesses(_ processes: [MlxProcess]) {
        var claimed = Set<Int>()
        for process in processes {
                let (pid, rssKB, port, path) = (process.pid, process.rssKB, process.port, process.path)
                if path?.contains("/local-ai-benchmark-") == true { continue }
                // A port can have several saved profiles, but a live PID has only one owner.
                let existing = model.mlxServers.indices.first {
                    !claimed.contains($0) && model.mlxServers[$0].pid == pid
                }
                let configured = model.mlxServers.indices.first {
                    let server = model.mlxServers[$0]
                    return !claimed.contains($0) && server.configured && server.port == port
                        && (!server.panel || panelMlxProcess?.processIdentifier == pid_t(pid))
                        && server.modelPath == path
                }
                if let i = existing ?? configured {
                    model.mlxServers[i].running = true
                    model.mlxServers[i].pid = pid
                    model.mlxServers[i].rssGB = Double(rssKB) / 1_048_576.0
                    claimed.insert(i)
                } else {
                    claimed.insert(model.mlxServers.count)
                    model.mlxServers.append(MlxServerState(
                        name: path.map { libraryKey(.mlx, $0).name }
                            ?? (process.vision ? "mlx-vlm" : "mlx server"),
                        port: port, binary: "", args: path.map { ["--model", $0] } ?? [],
                        running: true, pid: pid,
                        rssGB: Double(rssKB) / 1_048_576.0,
                        keepRunning: false, configured: false
                    ))
                }
        }
        for i in model.mlxServers.indices {
            if model.mlxServers[i].running, !claimed.contains(i) {
                model.mlxServers[i].running = false
                model.mlxServers[i].pid = nil
                model.mlxServers[i].rssGB = 0
            }
        }
        model.mlxServers.removeAll { !$0.configured && !$0.running }
        pollMlxActivity()
        pushUpdate()
    }

    private func fetchOllamaPs() {
        let generation = ollamaGeneration
        guard let url = URL(string: "\(ollamaBase)/api/ps") else { return }
        let req = URLRequest(url: url, timeoutInterval: 2.0)
        URLSession.shared.dataTask(with: req) { [weak self] data, resp, err in
            var models: [OllamaLoaded] = []
            var up = false
            if err == nil, let http = resp as? HTTPURLResponse, http.statusCode == 200,
               let data,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let arr = NativeStatus.ollamaModels(obj) {
                up = true
                for m in arr {
                    let name = m["name"] as? String ?? "?"
                    let bytes = Double(NativeStatus.ollamaBytes(m) ?? 0)
                    let ctx = (m["context_length"] as? NSNumber)?.intValue
                    var expires: Date? = nil
                    if let s = m["expires_at"] as? String {
                        let df = ISO8601DateFormatter()
                        df.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                        if let d = df.date(from: s) { expires = d }
                        else {
                            let df2 = ISO8601DateFormatter()
                            if let d = df2.date(from: s) { expires = d }
                        }
                    }
                    models.append(OllamaLoaded(name: name, sizeGB: bytes / 1_073_741_824.0,
                                               contextLength: ctx, expiresAt: expires))
                }
            }
            DispatchQueue.main.async {
                guard self?.ollamaGeneration == generation else { return }
                self?.model.ollamaUp = up
                self?.model.loaded = models
                self?.pushUpdate()
            }
        }.resume()
    }

    private func fetchOllamaTags() {
        let generation = ollamaGeneration
        guard let url = URL(string: "\(ollamaBase)/api/tags") else { return }
        let req = URLRequest(url: url, timeoutInterval: 2.0)
        URLSession.shared.dataTask(with: req) { [weak self] data, resp, _ in
            var names: [String] = []
            if (resp as? HTTPURLResponse)?.statusCode == 200, let data,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let arr = NativeStatus.ollamaModels(obj) {
                names = arr.compactMap { $0["name"] as? String }
            }
            DispatchQueue.main.async {
                guard self?.ollamaGeneration == generation else { return }
                self?.model.installed = names
                self?.pushUpdate()
            }
        }.resume()
    }

    func contentHeightChanged(_ height: CGFloat, for view: PanelContentView) {
        let maxH = (NSScreen.main?.visibleFrame.height ?? 900) - 40
        let h = min(max(height, 320), maxH)
        if view === contentView, let popover {
            popover.contentSize = NSSize(width: PanelContentView.preferredWidth, height: h)
        } else if let win = view.window {
            win.setContentSize(NSSize(width: win.contentLayoutRect.width, height: h))
        }
    }

    func pushUpdate() {
        model.activity = RuntimeActivity(app: self)
        trackSessions()
        logJobTransitions()
        if journal != nil {
            do {
                var work = model.operationLabels
                if let job = model.tuningJob { work.append(job) }
                if runtimeHub.busyLocally { work.append("local server operation") }
                try journal?.record(work)
            } catch {
                journal = nil
                model.operationError = "Couldn’t save pending operations. Check available disk space."
            }
        }
        if popover?.isShown == true { contentView?.rebuild() }
        debugContent?.rebuild()
        management?.update(tick: false)
    }

    // MARK: Ollama actions

    private func postGenerate(model name: String, keepAlive: Any, contextTokens: Int? = nil) {
        if model.deleting || model.engineJobs[.ollama]?.failed == false {
            report("Wait for Ollama maintenance or deletion to finish."); return
        }
        var options: [String: Any] = ["num_predict": 1]
        if let contextTokens { options["num_ctx"] = contextTokens }
        let payload: [String: Any] = [
            "model": name, "prompt": "", "keep_alive": keepAlive,
            "stream": false, "options": options
        ]
        guard let url = URL(string: "\(ollamaBase)/api/generate") else { report("Check the Ollama address."); return }
        guard model.pendingLoads.insert(name).inserted else { return }
        pushUpdate()
        var req = URLRequest(url: url, timeoutInterval: 180)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        URLSession.shared.dataTask(with: req) { [weak self] data, response, error in
            let reason = error?.localizedDescription ?? data.flatMap {
                (try? JSONSerialization.jsonObject(with: $0) as? [String: Any])?["error"] as? String
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            DispatchQueue.main.async {
                self?.model.pendingLoads.remove(name)
                self?.pushUpdate()
                if reason != nil || !(200..<300).contains(status) {
                    self?.report("Ollama couldn’t change \(shortModelName(name)): \(reason ?? "HTTP \(status)")")
                }
                self?.refreshOllama()
            }
        }.resume()
    }

    func unloadModel(_ name: String) {
        notePanelIntent(.ollama, name)
        postGenerate(model: name, keepAlive: 0)
    }
    func loadModel(_ name: String) {
        guard canStart(.ollama) else { return }
        notePanelIntent(.ollama, name)
        postGenerate(model: name, keepAlive: "30m",
                     contextTokens: contextWindowTokens(for: .ollama, ref: name))
    }

    /// What a Flush would reclaim right now: the loaded Ollama models and the running servers,
    /// split into those this panel started and those it didn't.
    func flushPlan() -> FlushPlan {
        var p = FlushPlan()
        for m in model.loaded {
            p.ollamaNames.append(m.name)
            p.panelGB += m.sizeGB
        }
        for s in model.mlxServers where s.running {
            let gb = s.weightsGB > 0 ? s.weightsGB : s.rssGB
            let item = FlushItem(label: "\(shortModelName(s.name)) on :\(s.port)") { [weak self] in self?.stopMlx(s) }
            if s.panel, let process = panelMlxProcess, process.isRunning, Int(process.processIdentifier) == s.pid {
                p.panel.append(item); p.panelGB += gb
            } else { p.external.append(item); p.externalGB += gb }
        }
        for s in model.splashServers where s.running {
            let item = FlushItem(label: "\(s.shortName) on :\(s.port)") { [weak self] in self?.stopSplash(s) }
            if s.label == AppDelegate.panelSplashLabel { p.panel.append(item); p.panelGB += s.memGB }
            else { p.external.append(item); p.externalGB += s.memGB }
        }
        for (profile, pid) in runtimeHub.ownedInstances {
            p.panelGB += Double(runtimeHub.observations[profile.id]?.memoryBytes ?? 0) / 1_073_741_824
            p.panel.append(FlushItem(label: "\(profile.id) on :\(profile.port)") { [weak self] in
                guard let self, self.runtimeHub.pid(profile.id) == pid else { return }
                do { try self.runtimeHub.stop(profile.id) } catch { self.report(error.localizedDescription) }
            })
        }
        if let loaded = localAPI.model, !localAPI.busy {
            p.panel.append(FlushItem(label: "Local API · \(loaded.name)") { [weak self] in
                guard let self, self.localAPI.model?.token == loaded.token else { return }
                do { try self.localAPI.unload(token: loaded.token) } catch { self.report(error.localizedDescription) }
            })
            p.panelGB += Double(loaded.memoryBytes ?? 0) / 1_073_741_824
        }
        return p
    }

    /// Unload the plan's Ollama models and stop its servers; `includeExternal` also stops the
    /// servers the panel didn't start.
    func performFlush(_ plan: FlushPlan, includeExternal: Bool) {
        for name in plan.ollamaNames { unloadModel(name) }
        for item in plan.panel { item.stop() }
        if includeExternal { for item in plan.external { item.stop() } }
        for delay in [1.5, 4.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.refreshAll() }
        }
    }

    // MARK: MLX actions

    func stopMlx(_ srv: MlxServerState) {
        guard let pid = srv.pid else { return }
        notePanelIntent(.mlx, srv.modelPath)
        guard MlxProcess.isCurrent(srv, pid: pid) else { refreshMlx(); return }
        if kill(pid_t(pid), SIGTERM) != 0 { report("Couldn’t stop \(srv.name). Refresh and try again.") }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.refreshMlx()
        }
    }

    func startMlx(_ srv: MlxServerState) {
        guard canStart(.mlx) else { return }
        guard nativePortAvailable(srv.port, for: .mlx) else { return }
        guard !model.mlxServers.contains(where: { $0.running && $0.port == srv.port }) else {
            report("Port \(srv.port) is in use. Stop that server before starting \(srv.name).")
            return
        }
        notePanelIntent(.mlx, srv.modelPath)
        let process = launchMlx(srv)
        if srv.panel { panelMlxProcess = process }
        if process == nil { report("Couldn’t start \(srv.name). Check the MLX executable and port.") }
    }

    static func mlxLogPath(port: Int) -> String { "\(AppPaths.logPrefix)-mlx-\(port).log" }

    @discardableResult
    private func launchMlx(_ srv: MlxServerState) -> Process? {
        guard (1...65535).contains(srv.port), !srv.binary.isEmpty else { return nil }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: srv.binary)
        task.arguments = srv.args
        let logPath = AppDelegate.mlxLogPath(port: srv.port)
        FileManager.default.createFile(atPath: logPath, contents: nil)
        let log = FileHandle(forWritingAtPath: logPath)
        task.standardOutput = log ?? FileHandle.nullDevice
        task.standardError = log ?? FileHandle.nullDevice
        guard (try? task.run()) != nil else { return nil }
        mlxGeneration &+= 1
        mlxTails[srv.port] = nil
        if let i = model.mlxServers.firstIndex(where: {
            $0.name == srv.name && $0.port == srv.port && $0.binary == srv.binary && $0.args == srv.args
        }) {
            model.mlxServers[i].running = true
            model.mlxServers[i].pid = Int(task.processIdentifier)
            model.mlxServers[i].rssGB = 0
        }
        pushUpdate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.refreshMlx()
        }
        return task
    }

    // MARK: Splash

    nonisolated static let splashCLI = AppPaths.firstExecutable(
        ["~/.local/bin/splash", "/opt/homebrew/bin/splash", "/usr/local/bin/splash"]
        + AppPaths.userAgents().compactMap { agent in
            guard let command = AppPaths.agentCommand(agent.plist),
                  (command.exe as NSString).lastPathComponent == "splash" else { return nil }
            return command.exe
        })
        ?? AppPaths.expand("~/.local/bin/splash")
    nonisolated static let splashModelsDir = AppPaths.expand("~/Library/Application Support/Splash/models")

    /// A Splish checkout (github.com/publicExcess/splish, a Splash fork tuned for M5 GPUs): the
    /// `splishDir` setting, else a checkout seen in a LaunchAgent or process, else a usual clone
    /// location. Run from source, Splish keeps its installs in <checkout>/install/models.
    private nonisolated static let splishLocation = LockedLocation(findSplishRoot(hint: nil))
    nonisolated static var splishRoot: String? {
        get { splishLocation.path }
        set { splishLocation.path = newValue }
    }

    nonisolated static func findSplishRoot(hint: String?) -> String? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let dir = UserDefaults.standard.string(forKey: "splishDir"), !dir.isEmpty { candidates.append(dir) }
        if let hint { candidates.append(hint) }
        candidates += AppPaths.userAgents().compactMap { agent in
            guard let command = AppPaths.agentCommand(agent.plist),
                  (command.exe as NSString).lastPathComponent == "splish" else { return nil }
            return (command.exe as NSString).deletingLastPathComponent
        }
        candidates += ["~/splish", "~/src/splish", "~/Developer/splish", "~/code/splish",
                       "~/projects/splish", "~/git/splish", "~/GitHub/splish"]
        // resolved, so it compares equal to the resolved install and assembly paths
        return candidates.map { (AppPaths.expand($0) as NSString).resolvingSymlinksInPath }
            .first { fm.isExecutableFile(atPath: "\($0)/splish") && fm.fileExists(atPath: "\($0)/install/launcher.py") }
    }

    /// Model stores to scan: Splash's, then the Splish checkout's.
    nonisolated static var splashModelRoots: [String] {
        [splashModelsDir] + (splishRoot.map { ["\($0)/install/models"] } ?? [])
    }

    /// "Splish" for paths inside the Splish checkout, else "Splash".
    nonisolated static func splashEngine(for path: String) -> String {
        if let root = splishRoot, path.hasPrefix(root + "/") { return "Splish" }
        return "Splash"
    }

    /// The engine new Splash models start with: the `splashEngine` setting when Splish is present,
    /// else whichever is installed (Splash first).
    var preferredSplashEngine: String {
        guard AppDelegate.splishRoot != nil else { return "Splash" }
        if let e = UserDefaults.standard.string(forKey: "splashEngine") { return e == "Splish" ? "Splish" : "Splash" }
        return FileManager.default.isExecutableFile(atPath: AppDelegate.splashCLI) ? "Splash" : "Splish"
    }

    /// The engine that serves `id`: the one whose store has it, else the preferred one.
    func splashEngine(forModel id: String) -> String {
        guard AppDelegate.splishRoot != nil else { return "Splash" }
        let inSplish = model.splishInstalled.contains(id), inSplash = model.splashStoreInstalled.contains(id)
        if inSplish != inSplash { return inSplish ? "Splish" : "Splash" }
        return preferredSplashEngine
    }
    /// The panel's own Splash slot. Its plist is rewritten whenever a model is picked in
    /// the panel; it never starts at login and launchd never restarts it.
    static let panelSplashLabel = "\(AppPaths.agentPrefix).splash"
    static var panelSplashPort: Int {
        let agent = AppPaths.userAgents().first { $0.label == panelSplashLabel }
        let args = agent.flatMap { AppPaths.agentCommand($0.plist)?.args } ?? []
        return AppPaths.port("splashPort", fallback: AppPaths.flag("--port", in: args).flatMap(Int.init) ?? 8000)
    }
    static let panelSplashLog = "\(AppPaths.logPrefix)-splash.log"

    private typealias SplashProc = (pid: Int, ppid: Int, port: Int, model: String?, serving: Bool, engine: String, root: String)

    /// LaunchAgents whose program is the `splash` CLI with `serve` become start-able rows.
    private func loadSplashAgents() {
        AppDelegate.splishRoot = AppDelegate.findSplishRoot(hint: AppDelegate.splishRoot)
        var agents: [SplashServerState] = []
        for agent in AppPaths.userAgents() {
            let plist = agent.plist, label = agent.label
            guard
                let command = AppPaths.agentCommand(plist),
                ["splash", "splish"].contains((command.exe as NSString).lastPathComponent),
                command.args.first == "serve"
            else { continue }
            let exe = command.exe, args = command.args
            let isSplish = (exe as NSString).lastPathComponent == "splish"
            if isSplish, AppDelegate.splishRoot == nil {
                AppDelegate.splishRoot = AppDelegate.findSplishRoot(hint: (exe as NSString).deletingLastPathComponent)
            }
            func arg(_ flag: String) -> String? {
                AppPaths.flag(flag, in: args)
            }
            agents.append(SplashServerState(
                port: arg("--port").flatMap(Int.init) ?? 8000, label: label,
                agentModel: arg("--model"),
                logPath: plist["StandardOutPath"] as? String,
                engine: isSplish ? "Splish" : "Splash"))
        }
        // keep live state of rows that survive the reload
        let previous = model.splashServers
        model.splashServers = agents.map { a in
            guard var old = previous.first(where: { $0.label == a.label }) else { return a }
            if old.agentModel != a.agentModel { old.model = nil; old.ready = false }
            old.agentModel = a.agentModel
            old.port = a.port
            old.logPath = a.logPath
            old.engine = a.engine
            return old
        } + previous.filter { !$0.configured }
        loadSplashInstalled()
    }

    /// Every install Splash links: models/<org>/<repo:VARIANT> and .selections/<hash>
    /// (installs made with options such as --language-only live only there).
    func loadSplashInstalled() {
        var names = Set<String>()
        var languageOnly = Set<String>()
        var splish = Set<String>(), splash = Set<String>()
        var seen = Set<String>()
        for link in LibraryScanner.splashLinks() {
            let assembly = (link as NSString).resolvingSymlinksInPath
            guard seen.insert(assembly).inserted,
                  let record = LibraryScanner.readJSON("\(assembly)/model.json"),
                  let id = record["model"] as? String else { continue }
            names.insert(id)
            if AppDelegate.splashEngine(for: assembly) == "Splish" { splish.insert(id) } else { splash.insert(id) }
            if record["vision_format"] as? String == "none" { languageOnly.insert(id) }
        }
        model.splashInstalled = names.sorted()
        model.splishInstalled = splish
        model.splashStoreInstalled = splash
        model.splashLanguageOnly = languageOnly
    }

    func refreshSplash() {
        guard !scanningSplash else { return }
        scanningSplash = true
        splashGeneration &+= 1
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let procs = AppDelegate.findSplashProcesses()
            let agentPids = AppDelegate.launchdPids()
            DispatchQueue.main.async {
                guard let self else { return }
                self.scanningSplash = false
                self.applySplashProcesses(procs, agentPids: agentPids)
                for srv in self.model.splashServers where srv.running {
                    self.fetchSplashStatus(id: srv.id, port: srv.port)
                }
                self.readSplashLogs()
                self.pollSplashLogActivity()
                self.updateSplashJob()
                self.pushUpdate()
            }
        }
    }

    /// `splash serve` runs install/launcher.py (download/hash), which then execs the server;
    /// Splash 1.5 execs into `python -P -m server.server`, which drops the script path, so the
    /// install root comes from `--binary` or the interpreter. Splish runs server/server.py.
    /// The engine is a child of the server in every form.
    private nonisolated static func findSplashProcesses() -> [SplashProc] {
        let out = shell("ps -axo pid=,ppid=,command= | grep -E '(server/server\\.py|install/launcher\\.py serve|-m server\\.server( |$))' | grep -v grep")
        var procs: [SplashProc] = []
        for line in out.split(separator: "\n") {
            let parts = line.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 2,
                                                                       omittingEmptySubsequences: true)
            guard parts.count == 3, let pid = Int(parts[0]), let ppid = Int(parts[1]) else { continue }
            let cmd = String(parts[2])
            // Private benchmark/API servers have their own lifecycle, including during startup.
            if cmd.contains("/local-ai-benchmark-") { continue }
            let tokens = cmd.split(separator: " ").map(String.init)
            func capture(_ pattern: String) -> String? {
                guard let r = cmd.range(of: pattern, options: .regularExpression) else { return nil }
                return cmd[r].split(whereSeparator: { $0 == " " || $0 == "=" }).last.map(String.init)
            }
            // the checkout the scripts run from; only Splash-shaped folders count
            var likelyRoot: String?
            if let binary = capture("--binary[ =][^ ]+") {
                let parent = (binary as NSString).deletingLastPathComponent
                if ["engine", "build"].contains((parent as NSString).lastPathComponent) {
                    likelyRoot = (parent as NSString).deletingLastPathComponent
                }
            }
            if likelyRoot == nil, let script = tokens.first(where: {
                $0.hasSuffix("/server/server.py") || $0.hasSuffix("/install/launcher.py")
            }) {
                likelyRoot = ((script as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
            }
            if likelyRoot == nil, let exe = tokens.first,
               ["python", "python3"].contains((exe as NSString).lastPathComponent) {
                let comps = (exe as NSString).pathComponents
                if comps.count > 3, comps[comps.count - 2] == "bin" {
                    likelyRoot = NSString.path(withComponents: Array(comps.dropLast(3)))
                }
            }
            guard let root = likelyRoot,
                  FileManager.default.fileExists(atPath: "\(root)/install/launcher.py") else { continue }
            let splish = FileManager.default.isExecutableFile(atPath: "\(root)/splish")
            procs.append((pid, ppid, capture("--port[ =][0-9]+").flatMap(Int.init) ?? 8000,
                          capture("--model[ =][^ ]+"),
                          cmd.contains("server/server.py") || cmd.contains("-m server.server"),
                          splish ? "Splish" : "Splash", root))
        }
        // a launcher that forked its server would show up twice — keep the server
        return procs.filter { p in !procs.contains { $0.ppid == p.pid && $0.serving } }
    }

    /// label → pid for every loaded launchd job that is currently running.
    private nonisolated static func launchdPids() -> [String: Int] {
        var pids: [String: Int] = [:]
        for line in shell("/bin/launchctl list").split(separator: "\n") {
            let cols = line.split(separator: "\t")
            if cols.count == 3, let pid = Int(cols[0]) { pids[String(cols[2])] = pid }
        }
        return pids
    }

    private nonisolated static func shell(_ command: String) -> String {
        let task = Process()
        task.launchPath = "/bin/sh"
        task.arguments = ["-c", command]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return String(data: data, encoding: .utf8) ?? ""
    }

    private func applySplashProcesses(_ procs: [SplashProc], agentPids: [String: Int]) {
        var claimed = Set<Int>()
        func markRunning(_ i: Int, pid: Int, proc: SplashProc?) {
            if model.splashServers[i].pid != pid { model.splashServers[i].ready = false }
            model.splashServers[i].running = true
            model.splashServers[i].pid = pid
            if let proc {
                model.splashServers[i].port = proc.port
                model.splashServers[i].engine = proc.engine
                if proc.engine == "Splish", AppDelegate.splishRoot == nil {
                    AppDelegate.splishRoot = AppDelegate.findSplishRoot(hint: proc.root)
                    loadSplashInstalled()
                }
            }
            if model.splashServers[i].model == nil { model.splashServers[i].model = proc?.model }
        }
        // agents: launchd knows their pid; the server may be that pid or its child
        for i in model.splashServers.indices where model.splashServers[i].configured {
            let s = model.splashServers[i]
            if let pid = agentPids[s.label!] {
                let proc = procs.first { $0.pid == pid } ?? procs.first { $0.ppid == pid }
                markRunning(i, pid: proc?.pid ?? pid, proc: proc)
                if let proc { claimed.insert(proc.pid) }
            } else {
                model.splashServers[i] = SplashServerState(port: s.port, label: s.label,
                                                           agentModel: s.agentModel, logPath: s.logPath, engine: s.engine)
            }
        }
        // everything else is an ad-hoc `splash serve`
        let livePids = Set(procs.map(\.pid))
        model.splashServers.removeAll { !$0.configured && (!livePids.contains($0.pid ?? -1) || claimed.contains($0.pid ?? -1)) }
        for p in procs where !claimed.contains(p.pid) {
            if let i = model.splashServers.firstIndex(where: { !$0.configured && $0.pid == p.pid }) {
                markRunning(i, pid: p.pid, proc: p)
            } else {
                model.splashServers.append(SplashServerState(port: p.port, running: true, pid: p.pid, model: p.model,
                                                             engine: p.engine))
            }
        }
        // running first, then the panel slot, then other agents by label
        model.splashServers.sort { a, b in
            if a.running != b.running { return a.running }
            let ap = a.label == AppDelegate.panelSplashLabel, bp = b.label == AppDelegate.panelSplashLabel
            if ap != bp { return ap }
            return a.id < b.id
        }
    }

    private func fetchSplashStatus(id: String, port: Int) {
        let generation = splashGeneration
        guard let url = URL(string: "http://127.0.0.1:\(port)/status") else { return }
        URLSession.shared.dataTask(with: URLRequest(url: url, timeoutInterval: 2.0)) { [weak self] data, resp, _ in
            var obj: [String: Any]?
            if let http = resp as? HTTPURLResponse, http.statusCode == 200, let data {
                obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            }
            DispatchQueue.main.async {
                guard let self, self.splashGeneration == generation,
                      let i = self.model.splashServers.firstIndex(where: { $0.id == id && $0.port == port && $0.running })
                else { return }
                guard let obj, let status = NativeStatus.splash(obj) else {
                    self.model.splashServers[i].ready = false
                    self.pushUpdate()
                    return
                }
                func num(_ path: String...) -> Double? {
                    var cur: Any? = obj
                    for k in path { cur = (cur as? [String: Any])?[k] }
                    return (cur as? NSNumber)?.doubleValue
                }
                let gib = 1_073_741_824.0
                var s = self.model.splashServers[i]
                s.ready = status.health == .ready
                if let cur = status.memoryBytes { s.memGB = Double(cur) / gib }
                s.peakGB = (num("memory_actual", "peak_bytes") ?? 0) / gib
                s.contextTokens = num("maximum_context_tokens").map { Int($0) }
                let active = ["queued", "prefilling", "decoding"].reduce(0.0) { $0 + (num("scheduler", $1) ?? 0) }
                s.busy = active > 0
                if let m = (obj["instance"] as? [String: Any])?["model"] as? String { s.model = m }

                // Splash's richer counters (server/metrics.py). Rates are given directly when the
                // engine exposes them, else averaged from the lifetime counters.
                var metrics = s.metrics ?? SplashMetrics()
                metrics.prefillRate = num("metrics", "prefill_tokens_per_second")
                    ?? AppDelegate.rate(num("metrics", "prefill_input_tokens"), num("metrics", "prefill_wall_ms"))
                metrics.decodeRate = num("metrics", "decode_tokens_per_second")
                    ?? AppDelegate.rate(num("metrics", "decode_output_tokens"), num("metrics", "decode_wall_ms"))
                metrics.ttftP50 = num("metrics", "ttft_ms", "p50")
                metrics.ttftP95 = num("metrics", "ttft_ms", "p95")
                metrics.itlP50 = num("metrics", "itl_ms", "p50")
                metrics.itlP95 = num("metrics", "itl_ms", "p95")
                metrics.draftAcceptance = num("metrics", "draft_acceptance_rate")
                metrics.cacheHits = num("cache", "hits").map(Int.init)
                metrics.cacheReusedTokens = num("cache", "reused_tokens").map(Int.init)
                metrics.cacheColdMisses = num("cache", "cold_misses").map(Int.init)
                metrics.memoryPressure = obj["memory_pressure"] as? String
                metrics.thermal = obj["thermal_state"] as? String ?? metrics.thermal
                metrics.queued = num("scheduler", "queued").map(Int.init)
                metrics.oldestWaitMs = num("admission", "oldest_wait_ms")
                if let start = (obj["instance"] as? [String: Any])?["started_at"] {
                    if let d = start as? Double { metrics.uptime = Date().timeIntervalSince1970 - d }
                    else if let str = start as? String, let d = ISO8601DateFormatter().date(from: str) {
                        metrics.uptime = -d.timeIntervalSinceNow
                    }
                }
                s.metrics = metrics

                let prefilling = (num("scheduler", "prefilling") ?? 0) > 0
                let decoding = (num("scheduler", "decoding") ?? 0) > 0
                if prefilling || decoding {
                    var a = s.activity ?? ModelActivity()
                    a.live = true
                    a.updated = Date()
                    a.phase = prefilling ? .prefill : .decode
                    a.rate = prefilling ? metrics.prefillRate : metrics.decodeRate
                    a.fraction = nil               // live progress is only streamed to the caller
                    a.total = num("metrics", "prefill_input_tokens").map(Int.init)
                    a.contextTokens = s.contextTokens
                    s.activity = a
                } else if var a = s.activity, a.live {
                    a.live = false
                    a.updated = Date()
                    s.activity = a
                }

                if s.ready { s.lastLog = nil }
                self.model.splashServers[i] = s
                self.updateSplashJob()
                self.pushUpdate()
            }
        }.resume()
    }

    /// While a server is starting (download, hashing, warm-up) its log is the only progress signal.
    private func readSplashLogs() {
        for i in model.splashServers.indices {
            let s = model.splashServers[i]
            let wantsLog = (s.running && !s.ready)
                || (s.label == AppDelegate.panelSplashLabel && model.jobs.active(.splash) != nil)
            guard wantsLog, let path = s.logPath else { continue }
            model.splashServers[i].lastLog = AppDelegate.lastLogLine(path)
        }
    }

    nonisolated static func lastLogLine(_ path: String) -> String? {
        guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }
        let end = (try? fh.seekToEnd()) ?? 0
        try? fh.seek(toOffset: end > 4096 ? end - 4096 : 0)
        guard let data = try? fh.readToEnd(), let text = String(data: data, encoding: .utf8) else { return nil }
        let line = text.components(separatedBy: CharacterSet(charactersIn: "\r\n"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last { !$0.isEmpty }
        // drop the "HH:MM:SS " stamp Splash puts on each line
        return line.map { $0.replacingOccurrences(of: "^[0-9]{2}:[0-9]{2}:[0-9]{2} ", with: "",
                                                   options: .regularExpression) }
    }

    // MARK: live activity (prefill / decode)

    /// Capture groups of the first match; nil when the pattern doesn't match.
    private func groups(_ pattern: String, _ text: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (0..<m.numberOfRanges).map { i in
            let r = m.range(at: i)
            guard r.location != NSNotFound, let rr = Range(r, in: text) else { return "" }
            return String(text[rr])
        }
    }

    /// Fold the new tail of Ollama's llama.cpp log into per-slot state. Only a local Ollama
    /// writes a readable log; a custom `ollamaHost` has nothing we can tail.
    func pollOllamaActivity() {
        guard ollamaBase.contains("127.0.0.1") || ollamaBase.contains("localhost") else { return }
        let path = AppPaths.expand("~/.ollama/logs/server.log")
        for line in ollamaTail.newLines(path: path) { ingestOllama(line) }
        model.ollamaSlots = ollamaSlots.mapValues { AppDelegate.activity($0) }
    }

    /// Slot IDs repeat between runners. Don't present one runner's work on every row.
    static func activity(for m: OllamaLoaded, slots: [Int: ModelActivity]) -> ModelActivity? {
        let live = slots.values.filter { $0.live }
        if let ctx = m.contextLength, let hit = live.first(where: { $0.contextTokens == ctx }) { return hit }
        if !live.isEmpty, m.contextLength != nil, live.allSatisfy({ $0.contextTokens != nil }) { return nil }
        let last = slots.values.compactMap { $0.last }.max { $0.at < $1.at }
        return live.first ?? last.map { var a = ModelActivity(); a.live = false; a.last = $0; return a }
    }

    static func activity(_ s: OllamaSlot) -> ModelActivity {
        var a = ModelActivity()
        a.live = s.live && Date().timeIntervalSince(s.updated) < 60
        a.phase = s.phase
        a.fraction = s.fraction
        a.processed = s.phase == .decode ? s.generated : s.processed
        a.total = s.total
        a.contextTokens = s.contextTokens
        a.rate = s.phase == .decode ? s.decodeRate : s.rate
        a.elapsed = s.elapsed
        a.cacheReused = s.cacheReused
        a.truncated = s.truncated
        a.last = s.last
        a.updated = s.updated
        return a
    }

    private func ingestOllama(_ line: String) {
        guard let g = groups("id\\s+(\\d+) \\| task (-?\\d+) \\| (.*)$", line) else { return }
        let slot = Int(g[1]) ?? 0
        let task = Int(g[2]) ?? -1
        let body = g[3]
        var s = ollamaSlots[slot] ?? OllamaSlot()
        if task >= 0 { s.task = task }
        s.updated = Date()

        if body.hasPrefix("new prompt"),
           let h = groups("n_ctx_slot = (\\d+), n_keep = (\\d+), task\\.n_tokens = (\\d+)", body) {
            s.contextTokens = Int(h[1]); s.total = Int(h[3])
            s.processed = 0; s.fraction = 0; s.rate = nil; s.elapsed = nil
            s.prefillSeconds = nil; s.generated = nil; s.decodeRate = nil
            s.phase = .prefill; s.live = true; s.truncated = false; s.cacheReused = nil
        } else if body.hasPrefix("selected slot by LCP similarity"),
                  let h = groups("f_sim_best = ([\\d.]+)", body) {
            s.cacheReused = Double(h[1])
        } else if body.hasPrefix("prompt processing"),
                  let h = groups("n_tokens =\\s*(\\d+), progress = ([\\d.]+), t =\\s*([\\d.]+) s / ([\\d.]+) tokens per second", body) {
            s.processed = Int(h[1]); s.fraction = Double(h[2])
            s.elapsed = Double(h[3]); s.rate = Double(h[4]); s.prefillSeconds = Double(h[3])
            s.phase = .prefill; s.live = true
        } else if body.hasPrefix("n_gen"),
                  let h = groups("n_gen =\\s*(\\d+), tg =\\s*([\\d.]+) t/s, tg_3s =\\s*([\\d.]+) t/s", body) {
            s.generated = Int(h[1]); s.decodeRate = Double(h[2])
            s.phase = .decode; s.live = true
        } else if body.hasPrefix("stop processing"),
                  let h = groups("n_tokens = (\\d+), truncated = (\\d+)", body) {
            s.truncated = (Int(h[2]) ?? 0) > 0
            s.live = false
            var last = s.last ?? RequestStats()
            last.promptTokens = s.total ?? 0
            last.cachedTokens = Int(Double(s.total ?? 0) * (s.cacheReused ?? 0))
            last.outputTokens = max(0, (Int(h[1]) ?? 0) - (s.total ?? 0))
            last.prefillSeconds = s.prefillSeconds
            last.decodeRate = s.decodeRate
            last.at = Date()
            s.last = last
        }
        ollamaSlots[slot] = s
    }

    /// MLX servers log prompt-processing progress but no generation rate, so the row shows a
    /// percentage bar while reading and a plain "Generating" once the prompt is in.
    func pollMlxActivity() {
        for i in model.mlxServers.indices where model.mlxServers[i].running {
            let port = model.mlxServers[i].port
            var tail = mlxTails[port] ?? LogTail()
            let lines = tail.newLines(path: AppDelegate.mlxLogPath(port: port), seedBytes: 65_536)
            mlxTails[port] = tail
            guard !lines.isEmpty else { continue }
            var a = model.mlxServers[i].activity
            for line in lines {
                guard let h = groups("Prompt processing progress: (\\d+)/(\\d+)", line) else { continue }
                let done = Int(h[1]) ?? 0, total = Int(h[2]) ?? 0
                var n = ModelActivity()
                n.live = true
                n.processed = done
                n.total = total
                n.fraction = total > 0 ? Double(done) / Double(total) : nil
                n.phase = (total > 0 && done >= total) ? .decode : .prefill
                n.updated = Date()
                n.last = a?.last
                a = n
            }
            model.mlxServers[i].activity = a
        }
    }

    /// Splash streams live prompt progress only to the client that asked for it, so from the
    /// outside its log gives the finished-request summary and the thermal transitions.
    func pollSplashLogActivity() {
        for i in model.splashServers.indices where model.splashServers[i].running {
            guard let path = model.splashServers[i].logPath else { continue }
            let id = model.splashServers[i].id
            var tail = splashTails[id] ?? LogTail()
            let lines = tail.newLines(path: path)
            splashTails[id] = tail
            guard !lines.isEmpty else { continue }
            var s = model.splashServers[i]
            var metrics = s.metrics ?? SplashMetrics()
            for line in lines {
                if let h = groups("Done . input ([\\d,]+) . cached ([\\d,]+) . output ([\\d,]+).*?TTFT ([\\d.]+)s . ([\\d.]+) tok/s", line) {
                    var last = s.activity?.last ?? RequestStats()
                    last.promptTokens = AppDelegate.number(h[1])
                    last.cachedTokens = AppDelegate.number(h[2])
                    last.outputTokens = AppDelegate.number(h[3])
                    last.prefillSeconds = Double(h[4])
                    last.decodeRate = Double(h[5])
                    last.at = Date()
                    var a = s.activity ?? ModelActivity()
                    a.live = false
                    a.last = last
                    a.updated = Date()
                    s.activity = a
                } else if let h = groups("Thermal state: (\\w+) . (\\w+)", line) {
                    metrics.thermal = h[2]
                }
            }
            s.metrics = metrics
            model.splashServers[i] = s
        }
    }

    /// "69,303" → 69303
    static func number(_ s: String) -> Int { Int(s.replacingOccurrences(of: ",", with: "")) ?? 0 }

    /// tokens per second from a token count and a duration in milliseconds.
    static func rate(_ tokens: Double?, _ ms: Double?) -> Double? {
        guard let t = tokens, let m = ms, t > 0, m > 0 else { return nil }
        return t * 1000 / m
    }

    func stopSplash(_ srv: SplashServerState) {
        guard let pid = srv.pid else { return }
        notePanelIntent(.splash, srv.model ?? srv.agentModel)
        guard AppDelegate.currentSplash(srv, pid: pid) else { refreshSplash(); return }
        if kill(pid_t(pid), SIGTERM) != 0 { report("Couldn’t stop \(srv.shortName). Refresh and try again.") }
        for delay in [1.5, 5.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.refreshSplash() }
        }
    }

    /// Reserve the port while switching to a saved server. Only stop recognized instances.
    func startSplash(_ srv: SplashServerState) {
        guard let label = srv.label, canStart(.splash) else { return }
        guard nativePortAvailable(srv.port, for: .splash) else { return }
        model.reservedSplashPort = srv.port
        model.pendingSplashStart = label
        pushUpdate()
        notePanelIntent(.splash, srv.agentModel)
        for s in model.splashServers where s.running && s.port == srv.port { notePanelIntent(.splash, s.model) }
        freeSplashPort(srv.port, except: srv.id, jobID: nil) { [weak self] in
            guard let self else { return }
            if !self.launchAgent(label) {
                self.model.pendingSplashStart = nil
                self.report("Couldn’t start \(label). Check the saved server settings.")
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                    guard let self, self.model.pendingSplashStart == label else { return }
                    self.model.pendingSplashStart = nil
                    self.pushUpdate()
                    self.refreshSplash()
                }
            }
        }
    }

    /// Point the panel's Splash slot at `modelID` ("org/repo:VARIANT") and start it.
    /// Splash downloads and verifies the model itself on first use.
    func serveInSplash(_ modelID: String, languageOnly: Bool = false, engine requestedEngine: String? = nil, cachedRevision: String? = nil) {
        guard canStart(.splash) else { return }
        let port = AppDelegate.panelSplashPort
        guard nativePortAvailable(port, for: .splash) else { return }
        model.reservedSplashPort = port
        let engine = requestedEngine ?? splashEngine(forModel: modelID)
        notePanelIntent(.splash, modelID)
        for s in model.splashServers where s.running && s.port == AppDelegate.panelSplashPort { notePanelIntent(.splash, s.model) }
        let job = HFJob(target: .splash, model: modelID, status: "Preparing \(engine)…")
        model.jobs.begin(job)
        pushUpdate()
        freeSplashPort(port, except: nil, jobID: job.id) { [weak self] in
            guard let self, self.model.jobs.active(id: job.id) != nil else { return }
            guard AppDelegate.panelSplashPort == port else { self.failJob(job.id, "The Splash port changed. Try again."); return }
            do { try self.writePanelSplashAgent(model: modelID, languageOnly: languageOnly, engine: engine, cachedRevision: cachedRevision) }
            catch { self.failJob(job.id, error.localizedDescription); return }
            let domain = "gui/\(getuid())"
            _ = AppDelegate.launchctl(["bootout", "\(domain)/\(AppDelegate.panelSplashLabel)"])
            self.loadSplashAgents()
            guard AppDelegate.launchctl(["bootstrap", domain, self.panelSplashPlistPath]) == 0,
                  self.launchAgent(AppDelegate.panelSplashLabel) else {
                self.failJob(job.id, "Couldn’t start \(engine). Check the engine installation and try again.")
                return
            }
            self.model.jobs.update(job.id) { $0.status = "Starting \(engine)…"; $0.started = Date() }
            self.pushUpdate()
        }
    }

    private var panelSplashPlistPath: String {
        (launchAgentsDir as NSString).appendingPathComponent("\(AppDelegate.panelSplashLabel).plist")
    }

    private func writePanelSplashAgent(model modelID: String, languageOnly: Bool, engine: String, cachedRevision: String?) throws {
        let home = AppPaths.home
        let cli = engine == "Splish" ? AppDelegate.splishRoot.map { "\($0)/splish" } ?? AppDelegate.splashCLI
                                     : AppDelegate.splashCLI
        var args = [cli, "serve", "--model", modelID]
            + (languageOnly ? ["--language-only"] : [])
            + ["--host", "127.0.0.1", "--port", "\(AppDelegate.panelSplashPort)"]
        if let cachedRevision { args += ["--offline", "--revision", cachedRevision] }
        if let tokens = contextWindowTokens(for: .splash, ref: modelID) {
            args += ["--max-context", "\(tokens)"]
        }
        let plist: [String: Any] = [
            "Label": AppDelegate.panelSplashLabel,
            "ProgramArguments": args,
            "RunAtLoad": false,
            "KeepAlive": false,
            "EnvironmentVariables": ["PATH": "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"],
            "StandardOutPath": AppDelegate.panelSplashLog,
            "StandardErrorPath": AppDelegate.panelSplashLog,
        ]
        // fresh log per model, so progress and errors belong to this run
        FileManager.default.createFile(atPath: AppDelegate.panelSplashLog, contents: Data())
        try FileManager.default.createDirectory(atPath: launchAgentsDir, withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: URL(fileURLWithPath: panelSplashPlistPath), options: .atomic)
    }

    private func failJob(_ id: UUID, _ reason: String) {
        guard model.jobs.update(id, { $0.failed = true; $0.status = reason }) else { return }
        report(reason)
    }

    private static func currentSplash(_ server: SplashServerState, pid: Int) -> Bool {
        if let label = server.label, launchdPids()[label] == pid { return true }
        return findSplashProcesses().contains { $0.pid == pid && $0.port == server.port && $0.engine == server.engine }
    }

    /// Only stop the instances the user saw. Never infer ownership from a listener's name.
    private func freeSplashPort(_ port: Int, except id: String?, jobID: UUID?, then next: @escaping () -> Void) {
        func failed(_ reason: String) {
            if let jobID { failJob(jobID, reason) }
            else { model.pendingSplashStart = nil; report(reason) }
        }
        let servers = model.splashServers.filter { $0.running && $0.port == port && $0.id != id }
        let external = servers.filter { $0.label != AppDelegate.panelSplashLabel }
        if !external.isEmpty {
            let alert = NSAlert()
            alert.messageText = "Switch servers on port \(port)?"
            alert.informativeText = "This stops \(external.map(\.displayName).joined(separator: ", ")) and interrupts any requests it’s serving."
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Switch Server").hasDestructiveAction = true
            guard alert.runModal() == .alertSecondButtonReturn else {
                if let jobID { model.jobs.clear(jobID) }
                model.pendingSplashStart = nil
                pushUpdate()
                return
            }
        }
        guard jobID == nil || model.jobs.active(.splash)?.id == jobID else { return }
        for server in servers {
            guard let pid = server.pid, AppDelegate.currentSplash(server, pid: pid), kill(pid_t(pid), SIGTERM) == 0 else {
                failed("The server on port \(port) changed. Refresh and try again."); return
            }
        }
        let pids = Set(servers.compactMap(\.pid))
        let deadline = Date().addingTimeInterval(60)
        func check() {
            DispatchQueue.global(qos: .utility).async {
                let listeners = AppDelegate.listeningPids(port: port)
                let stillStopping = pids.contains { kill(pid_t($0), 0) == 0 }
                DispatchQueue.main.async {
                    guard jobID == nil || self.model.jobs.active(.splash)?.id == jobID else { return }
                    if listeners.isEmpty, !stillStopping { next(); return }
                    if !Set(listeners).isSubset(of: pids) || Date() >= deadline {
                        failed("Port \(port) is in use. Stop the other server or choose a different port.")
                    } else { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { check() } }
                }
            }
        }
        check()
    }

    /// PIDs with a listening socket on `port`.
    private nonisolated static func listeningPids(port: Int) -> [Int] {
        shell("/usr/sbin/lsof -nP -tiTCP:\(port) -sTCP:LISTEN")
            .split(whereSeparator: \.isNewline)
            .compactMap { Int($0) }
    }

    private func launchAgent(_ label: String) -> Bool {
        let domain = "gui/\(getuid())"
        if AppDelegate.launchctl(["kickstart", "\(domain)/\(label)"]) != 0 {
            // not bootstrapped (e.g. after a bootout) — load it, then start it
            let plist = AppPaths.userAgents().first { $0.label == label }?.path
                ?? (launchAgentsDir as NSString).appendingPathComponent("\(label).plist")
            guard AppDelegate.launchctl(["bootstrap", domain, plist]) == 0,
                  AppDelegate.launchctl(["kickstart", "\(domain)/\(label)"]) == 0 else { return false }
        }
        for delay in [1.0, 3.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.refreshSplash() }
        }
        return true
    }

    @discardableResult
    private static func launchctl(_ args: [String]) -> Int32 {
        let task = Process()
        task.launchPath = "/bin/launchctl"
        task.arguments = args
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return -1 }
        task.waitUntilExit()
        return task.terminationStatus
    }

    /// Follows a panel-started Splash model through download → warm-up → ready (or failure).
    private func updateSplashJob() {
        guard var job = model.jobs.active(.splash),
              let started = job.started else { return }
        let slot = model.splashServers.first { $0.label == AppDelegate.panelSplashLabel }
        if let slot, slot.running, slot.ready, slot.model.map({ AppDelegate.sameModel($0, job.model) }) ?? true {
            job.done = true
            job.fraction = 1
            job.status = "Ready on :\(slot.port)"
        } else if let slot, slot.running, slot.ready, let served = slot.model {
            job.failed = true
            job.status = "Serving \(served) on :\(slot.port) — not the requested model"
        } else if let slot, slot.running {
            job.status = slot.lastLog ?? "Starting Splash…"
        } else if Date().timeIntervalSince(started) > 8 {
            job.failed = true
            job.status = slot?.lastLog ?? "Splash exited — see \(AppDelegate.panelSplashLog)"
        }
        model.jobs.update(job.id) { $0 = job }
    }

    /// Splash reports the id it serves; a case-only difference is the same model.
    static func sameModel(_ a: String, _ b: String) -> Bool {
        a.trimmingCharacters(in: .whitespaces)
            .compare(b.trimmingCharacters(in: .whitespaces), options: .caseInsensitive) == .orderedSame
    }

    // MARK: Hugging Face

    private let hfBase = "https://huggingface.co/api"
    private var hfSearchTasks: [URLSessionDataTask] = []
    private var hfPendingQuery = ""
    private var hfDetailID: String?
    private var pullTask: Task<Void, Never>?

    /// Read once from the huggingface_hub token file, so gated repos list and resolve.
    private lazy var hfToken: String? = {
        let path = AppPaths.expand("~/.cache/huggingface/token")
        return (try? String(contentsOfFile: path, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }()

    private func hfRequest(_ path: String, query: [URLQueryItem] = []) -> URLRequest? {
        guard var comps = URLComponents(string: hfBase + path) else { return nil }
        if !query.isEmpty { comps.queryItems = query }
        guard let url = comps.url else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 15)
        if let hfToken, !hfToken.isEmpty { req.setValue("Bearer \(hfToken)", forHTTPHeaderField: "Authorization") }
        return req
    }

    /// Text models whose pipeline tag (when set) means a chat/completions server can use them.
    static let textPipelines: Set<String> = ["text-generation", "image-text-to-text", "any-to-any", "text2text-generation"]

    /// GGUF and MLX repos together, by downloads; `recentOnly` keeps those created in the last 90 days.
    /// An empty query clears the results. Only the newest query's answer is kept.
    func searchHF(_ query: String, recentOnly: Bool) {
        hfSearchGeneration &+= 1
        let generation = hfSearchGeneration
        hfSearchTasks.forEach { $0.cancel() }
        hfSearchTasks = []
        let q = query.trimmingCharacters(in: .whitespaces)
        hfPendingQuery = q
        guard !q.isEmpty else {
            model.hfResults = []
            model.hfQuery = ""
            model.hfSearching = false
            model.hfError = nil
            pushUpdate()
            return
        }
        model.hfSearching = true
        model.hfError = nil
        pushUpdate()
        let group = DispatchGroup()
        let lock = NSLock()
        var found: [HFRepo] = []
        var errors: [String] = []
        for format in [HFFormat.gguf, .mlx] {
            guard let req = hfRequest("/models", query: [
                URLQueryItem(name: "search", value: q),
                URLQueryItem(name: "filter", value: format == .gguf ? "gguf" : "mlx"),
                URLQueryItem(name: "sort", value: "downloads"),
                URLQueryItem(name: "direction", value: "-1"),
                URLQueryItem(name: "limit", value: "60"),
                URLQueryItem(name: "expand[]", value: "downloads"),
                URLQueryItem(name: "expand[]", value: "likes"),
                URLQueryItem(name: "expand[]", value: "createdAt"),
                URLQueryItem(name: "expand[]", value: "pipeline_tag"),
            ]) else { continue }
            group.enter()
            let task = URLSession.shared.dataTask(with: req) { data, resp, err in
                defer { group.leave() }
                if (err as? URLError)?.code == .cancelled { return }
                let iso = ISO8601DateFormatter()
                iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                guard let arr = data.flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [[String: Any]] }) else {
                    let msg = err?.localizedDescription ?? "Hugging Face search failed (HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0))"
                    lock.withLock { errors.append(msg) }
                    return
                }
                let repos: [HFRepo] = arr.compactMap { d in
                    guard let id = d["id"] as? String else { return nil }
                    if let tag = d["pipeline_tag"] as? String, !AppDelegate.textPipelines.contains(tag) { return nil }
                    return HFRepo(id: id, downloads: d["downloads"] as? Int ?? 0, likes: d["likes"] as? Int ?? 0,
                                  createdAt: (d["createdAt"] as? String).flatMap(iso.date(from:)), format: format)
                }
                lock.withLock { found += repos }
            }
            hfSearchTasks.append(task)
            task.resume()
        }
        group.notify(queue: .main) { [weak self] in
            guard let self, self.hfSearchGeneration == generation, self.hfPendingQuery == q else { return }
            var repos = found
            if recentOnly {
                let cutoff = Date().addingTimeInterval(-90 * 86_400)
                repos = repos.filter { ($0.createdAt ?? .distantPast) >= cutoff }
            }
            repos = Array(repos.sorted { $0.downloads > $1.downloads }.prefix(30))
            self.model.hfSearching = false
            self.model.hfResults = repos
            self.model.hfQuery = q
            self.model.hfError = repos.isEmpty
                ? (errors.first ?? (recentOnly ? "No GGUF or MLX text models from the last 90 days" : "No GGUF or MLX text models found"))
                : nil
            self.pushUpdate()
        }
    }

    /// Architecture/context from the repo's GGUF metadata, quants from its file tree.
    func fetchHFDetail(_ id: String, format: HFFormat) {
        hfDetailID = id
        model.hfDetail = nil
        model.hfDetailError = nil
        pushUpdate()
        if format == .mlx { fetchMlxDetail(id); return }
        guard let infoReq = hfRequest("/models/\(id)", query: [URLQueryItem(name: "expand[]", value: "gguf")]),
              let treeReq = hfRequest("/models/\(id)/tree/main", query: [URLQueryItem(name: "recursive", value: "true")])
        else { return }
        let group = DispatchGroup()
        var info: [String: Any]?
        var files: [[String: Any]] = []
        group.enter()
        URLSession.shared.dataTask(with: infoReq) { data, _, _ in
            info = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            group.leave()
        }.resume()
        group.enter()
        URLSession.shared.dataTask(with: treeReq) { data, _, _ in
            files = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [[String: Any]] } ?? []
            group.leave()
        }.resume()
        group.notify(queue: .main) { [weak self] in
            guard let self, self.hfDetailID == id else { return }
            let gguf = info?["gguf"] as? [String: Any]
            var arch = gguf?["architecture"] as? String
            if arch == "clip" { arch = nil }  // metadata came from an mmproj file
            self.model.hfDetail = HFRepoDetail(
                id: id, architecture: arch,
                contextTokens: (gguf?["context_length"] as? NSNumber)?.intValue,
                quants: AppDelegate.quants(from: files))
            self.model.hfDetailError = self.model.hfDetail?.quants.isEmpty == true ? "No GGUF weight files in \(id)" : nil
            self.pushUpdate()
        }
    }

    /// Group weight files by quant tag (split parts summed); skip projectors, imatrix, MTP heads.
    static func quants(from files: [[String: Any]]) -> [HFQuant] {
        var sizes: [String: Double] = [:]
        for f in files {
            guard f["type"] as? String == "file", let path = f["path"] as? String,
                  let tag = LibraryScanner.ggufQuantTag(path) else { continue }
            let size = ((f["lfs"] as? [String: Any])?["size"] as? NSNumber ?? f["size"] as? NSNumber)?.doubleValue ?? 0
            sizes[tag, default: 0] += size / 1_073_741_824.0
        }
        return sizes.map { HFQuant(tag: $0.key, sizeGB: $0.value) }.sorted { $0.sizeGB < $1.sizeGB }
    }

    /// MLX repos: model type, context and quantization from config.json; size from the safetensors.
    private func fetchMlxDetail(_ id: String) {
        guard let treeReq = hfRequest("/models/\(id)/tree/main", query: [URLQueryItem(name: "recursive", value: "true")]),
              let cfgURL = URL(string: "https://huggingface.co/\(id)/resolve/main/config.json")
        else { return }
        var cfgReq = URLRequest(url: cfgURL, timeoutInterval: 15)
        if let hfToken, !hfToken.isEmpty { cfgReq.setValue("Bearer \(hfToken)", forHTTPHeaderField: "Authorization") }
        let group = DispatchGroup()
        var cfg: [String: Any]?
        var files: [[String: Any]] = []
        group.enter()
        URLSession.shared.dataTask(with: cfgReq) { data, _, _ in
            cfg = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            group.leave()
        }.resume()
        group.enter()
        URLSession.shared.dataTask(with: treeReq) { data, _, _ in
            files = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [[String: Any]] } ?? []
            group.leave()
        }.resume()
        group.notify(queue: .main) { [weak self] in
            guard let self, self.hfDetailID == id else { return }
            let text = cfg?["text_config"] as? [String: Any]
            let ctx = (text?["max_position_embeddings"] ?? cfg?["max_position_embeddings"]) as? NSNumber
            let quant = (cfg?["quantization"] ?? cfg?["quantization_config"]) as? [String: Any]
            var tag = "BF16"
            if let mode = quant?["mode"] as? String, mode != "affine" {
                tag = mode.uppercased()                      // mxfp4 / mxfp8 / nvfp4
            } else if let bits = (quant?["bits"] as? NSNumber)?.intValue {
                tag = "\(bits)-bit"
            } else if let dtype = (cfg?["torch_dtype"] ?? text?["torch_dtype"] ?? cfg?["dtype"]) as? String {
                tag = ["bfloat16": "BF16", "float16": "F16", "float32": "F32"][dtype] ?? dtype
            }
            let bytes = files.reduce(0.0) { sum, f in
                guard let path = f["path"] as? String, path.hasSuffix(".safetensors") else { return sum }
                return sum + (((f["lfs"] as? [String: Any])?["size"] as? NSNumber ?? f["size"] as? NSNumber)?.doubleValue ?? 0)
            }
            self.model.hfDetail = HFRepoDetail(
                id: id, architecture: cfg?["model_type"] as? String, contextTokens: ctx?.intValue,
                quants: bytes > 0 ? [HFQuant(tag: tag, sizeGB: bytes / 1_073_741_824.0)] : [],
                format: .mlx, vision: cfg?["vision_config"] != nil)
            self.model.hfDetailError = bytes > 0 ? nil
                : (cfg == nil ? "Couldn't read \(id) — gated repos need `hf auth login`" : "No .safetensors weights in \(id)")
            self.pushUpdate()
        }
    }

    /// Read the selected engine's GGUF capabilities; unknown layouts are left to the engine.
    var splashArchitectures: Set<String>? {
        let root = preferredSplashEngine == "Splish" ? AppDelegate.splishRoot
            : EngineScanner.releaseRoot(wrapper: AppDelegate.splashCLI)
        guard let root, let text = try? String(contentsOfFile: "\(root)/install/gguf.py", encoding: .utf8),
              let range = text.range(of: #"(?s)TEXT_MODEL_TYPES\s*=\s*\{[^}]*\}"#, options: .regularExpression),
              let regex = try? NSRegularExpression(pattern: #"["']([^"']+)["']\s*:"#) else { return nil }
        let table = String(text[range])
        let names = regex.matches(in: table, range: NSRange(table.startIndex..., in: table)).compactMap {
            Range($0.range(at: 1), in: table).map { String(table[$0]) }
        }
        return names.isEmpty ? nil : Set(names)
    }

    /// Pull `hf.co/<repo>:<tag>` through Ollama's API with live progress, then load it.
    func pullToOllama(repo: String, tag: String) {
        guard canStart(.ollama) else { return }
        let name = "hf.co/\(repo):\(tag)"
        pullTask?.cancel()
        let pull = HFJob(target: .ollama, model: name, status: "Contacting Ollama…")
        model.jobs.begin(pull)
        pushUpdate()
        guard let url = URL(string: "\(ollamaBase)/api/pull") else { failJob(pull.id, "Check the Ollama address."); return }
        var req = URLRequest(url: url, timeoutInterval: 3600)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["model": name, "stream": true])
        pullTask = Task { [weak self] in
            func update(_ change: @escaping (inout HFJob) -> Void) {
                DispatchQueue.main.async {
                    guard let self, self.model.jobs.update(pull.id, change) else { return }
                    self.pushUpdate()
                }
            }
            do {
                let (bytes, resp) = try await URLSession.shared.bytes(for: req)
                guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
                    update { $0.failed = true; $0.status = "Ollama refused the pull (HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0))" }
                    return
                }
                var lastUpdate = Date.distantPast
                var weightsTotal = 0.0   // track the big weights layer; small template/params layers follow it
                var succeeded = false
                for try await line in bytes.lines {
                    guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
                    if let err = obj["error"] as? String {
                        update { $0.failed = true; $0.status = err }
                        return
                    }
                    let status = obj["status"] as? String ?? ""
                    if status == "success" { succeeded = true; break }
                    let total = (obj["total"] as? NSNumber)?.doubleValue ?? 0
                    let done = (obj["completed"] as? NSNumber)?.doubleValue ?? 0
                    if total > 0, total < weightsTotal { continue }
                    weightsTotal = max(weightsTotal, total)
                    // throttle UI updates; always pass phase changes through
                    guard total == 0 || Date().timeIntervalSince(lastUpdate) > 0.25 else { continue }
                    lastUpdate = Date()
                    update { job in
                        if total > 0 {
                            job.fraction = done / total
                            job.status = String(format: "Downloading %.1f / %.1f GB", done / 1_073_741_824, total / 1_073_741_824)
                        } else {
                            job.fraction = status == "success" ? 1 : nil
                            job.status = status.prefix(1).uppercased() + status.dropFirst()
                        }
                    }
                }
                guard succeeded, !Task.isCancelled else {
                    update { $0.failed = true; $0.status = "Download interrupted. Try again to resume." }
                    return
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.model.jobs.update(pull.id, { job in
                        job.done = true
                        job.fraction = 1
                        job.status = "Downloaded \(shortModelName(name))"
                    }) else { return }
                    self.loadModel(name)
                }
            } catch {
                let cancelled = (error as? URLError)?.code == .cancelled || error is CancellationError
                update { $0.failed = true; $0.status = cancelled ? "Cancelled" : error.localizedDescription }
            }
        }
    }

    // MARK: MLX from Hugging Face

    /// The venv that holds mlx-lm, mlx-vlm and huggingface_hub: the `mlxBinDir` setting, else the
    /// folder of a configured server, else a venv in a usual place.
    private var mlxBinDir: String {
        if let dir = UserDefaults.standard.string(forKey: "mlxBinDir"), !dir.isEmpty {
            return AppPaths.expand(dir)
        }
        if let dir = model.mlxServers.first(where: { $0.configured && !$0.binary.isEmpty })
            .map({ ($0.binary as NSString).deletingLastPathComponent }) { return dir }
        let found = AppPaths.firstExecutable(["~/.venv-mlx/bin/mlx_lm.server", "~/.venv/bin/mlx_lm.server",
                                             "~/mlx/bin/mlx_lm.server", "~/.local/pipx/venvs/mlx-lm/bin/mlx_lm.server"])
        return found.map { ($0 as NSString).deletingLastPathComponent } ?? AppPaths.expand("~/.venv-mlx/bin")
    }
    /// Whether an MLX Python environment was found (the MLX section hides without one).
    var hasMlxEnv: Bool { FileManager.default.isExecutableFile(atPath: "\(mlxBinDir)/python") }
    static var panelMlxPort: Int {
        let entries = (try? Data(contentsOf: URL(fileURLWithPath: "\(AppPaths.stateDir)/mlx_servers.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [[String: Any]] } ?? []
        return AppPaths.port("mlxPort", fallback: entries.first { $0["panel"] as? Bool == true }?["port"] as? Int ?? 8081)
    }
    nonisolated static let hfHubDir = AppPaths.expand("~/.cache/huggingface/hub")
    private var mlxDownload: Process?
    private var panelMlxProcess: Process?

    /// model_type values each server can load, read from the installed mlx_lm / mlx_vlm packages.
    lazy var mlxTypes = readMlxTypes()

    private func readMlxTypes() -> (lm: Set<String>, vlm: Set<String>) {
        Self.installedMlxTypes(mlxBinDir)
    }

    nonisolated static func installedMlxTypes(_ mlxBinDir: String) -> (lm: Set<String>, vlm: Set<String>) {
        let fm = FileManager.default
        let lib = ((mlxBinDir as NSString).deletingLastPathComponent as NSString).appendingPathComponent("lib")
        guard let py = (try? fm.contentsOfDirectory(atPath: lib))?.first(where: { $0.hasPrefix("python") }) else { return ([], []) }
        let site = "\(lib)/\(py)/site-packages"
        let lm = (try? fm.contentsOfDirectory(atPath: "\(site)/mlx_lm/models")) ?? []
        let vlm = (try? fm.contentsOfDirectory(atPath: "\(site)/mlx_vlm/models")) ?? []
        return (Set(lm.filter { $0.hasSuffix(".py") }.map { String($0.dropLast(3)) }),
                Set(vlm.filter { !$0.contains(".") && !$0.hasPrefix("_") }))
    }

    /// Which server runs a model type (vision models prefer mlx_vlm), or nil if neither knows it.
    func mlxServer(for modelType: String?, vision: Bool) -> String? {
        AppDelegate.mlxServer(types: mlxTypes, modelType: modelType, vision: vision)
    }

    nonisolated static func mlxServer(types: (lm: Set<String>, vlm: Set<String>), modelType: String?, vision: Bool) -> String? {
        guard let t = modelType else { return "mlx_lm.server" }
        if vision, types.vlm.contains(t) { return "mlx_vlm.server" }
        if types.lm.contains(t) { return "mlx_lm.server" }
        if types.vlm.contains(t) { return "mlx_vlm.server" }
        return nil
    }

    /// Text models in the Hugging Face cache that look like MLX conversions the venv can serve.
    func loadMlxCached() {
        let hub = AppDelegate.hfHubDir
        let types = mlxTypes
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let fm = FileManager.default
            var found: [MlxCachedModel] = []
            for dir in (try? fm.contentsOfDirectory(atPath: hub)) ?? [] where dir.hasPrefix("models--") {
                guard let sep = dir.dropFirst(8).range(of: "--") else { continue }
                let rest = dir.dropFirst(8)
                let repo = rest[..<sep.lowerBound] + "/" + rest[sep.upperBound...]
                if repo.range(of: "(?i)asr|tts|whisper|voice|audio|speech|parakeet|diariz", options: .regularExpression) != nil { continue }
                let snaps = "\(hub)/\(dir)/snapshots"
                let newest = ((try? fm.contentsOfDirectory(atPath: snaps)) ?? [])
                    .map { "\(snaps)/\($0)" }
                    .max { (try? fm.attributesOfItem(atPath: $0)[.modificationDate] as? Date ?? .distantPast) ?? .distantPast
                         < (try? fm.attributesOfItem(atPath: $1)[.modificationDate] as? Date ?? .distantPast) ?? .distantPast }
                guard let snap = newest,
                      let data = fm.contents(atPath: "\(snap)/config.json"),
                      let cfg = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                let quantized = cfg["quantization"] != nil || cfg["quantization_config"] != nil
                guard quantized || repo.lowercased().contains("mlx") else { continue }
                let weights = ((try? fm.contentsOfDirectory(atPath: snap)) ?? []).filter { $0.hasSuffix(".safetensors") }
                guard !weights.isEmpty,
                      let server = AppDelegate.mlxServer(types: types, modelType: cfg["model_type"] as? String,
                                                         vision: cfg["vision_config"] != nil)
                else { continue }
                let bytes = weights.reduce(0.0) { sum, f in
                    let real = ("\(snap)/\(f)" as NSString).resolvingSymlinksInPath
                    return sum + ((try? fm.attributesOfItem(atPath: real)[.size] as? NSNumber)?.doubleValue ?? 0)
                }
                found.append(MlxCachedModel(repo: String(repo), path: snap, server: server, sizeGB: bytes / 1_073_741_824.0))
            }
            found.sort { $0.repo.lowercased() < $1.repo.lowercased() }
            DispatchQueue.main.async {
                self.model.mlxCached = found
                self.pushUpdate()
            }
        }
    }

    /// Runs huggingface_hub's snapshot_download in the MLX venv and prints byte progress as JSON lines.
    private static let hfDownloadScript = """
    import json, os, sys, time
    from tqdm import tqdm
    from huggingface_hub import snapshot_download

    class Report(tqdm):
        def __init__(self, *a, **k):
            k["disable"] = False
            k["file"] = open(os.devnull, "w")
            super().__init__(*a, **k)
        def refresh(self, *a, **k):
            if self.unit == "B" and time.monotonic() - getattr(self, "_t", 0.0) > 0.25:
                self._t = time.monotonic()
                print(json.dumps({"bar": self.desc, "done": self.n, "total": self.total or 0}), flush=True)
            return super().refresh(*a, **k)
        def update(self, n=1):
            r = super().update(n)
            self.refresh()
            return r

    print(json.dumps({"path": snapshot_download(sys.argv[1], tqdm_class=Report)}), flush=True)
    """

    /// Download `repo` into the Hugging Face cache (resumable), then serve it in the panel's MLX slot.
    func downloadToMlx(repo: String, sizeGB: Double, server: String) {
        guard canStart(.mlx) else { return }
        cancelMlxDownload()
        model.jobs.begin(HFJob(target: .mlx, model: repo, status: "Starting download…"))
        pushUpdate()
        runMlxDownload(repo: repo, sizeGB: sizeGB, server: server, xet: true)
    }

    private func runMlxDownload(repo: String, sizeGB: Double, server: String, xet: Bool) {
        guard let jobID = model.jobs.active(.mlx)?.id else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "\(mlxBinDir)/python")
        p.arguments = ["-I", "-c", AppDelegate.hfDownloadScript, repo]
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "HF_HUB_DISABLE_PROGRESS_BARS")
        if !xet { env["HF_HUB_DISABLE_XET"] = "1" }  // Xet sometimes dies with "Unable to parse string as hex hash"
        p.environment = env
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        let expected = sizeGB * 1_073_741_824
        var buffer = Data(), errTail = Data(), path: String?, best = 0.0
        var finished = false
        let lock = NSLock()
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            lock.lock()
            defer { lock.unlock() }
            guard !finished else { return }
            let chunk = h.availableData
            guard !chunk.isEmpty else { return }
            buffer.append(chunk)
            var lines: [Data] = []
            while let nl = buffer.firstIndex(of: 0x0A) {
                lines.append(buffer[buffer.startIndex..<nl])
                buffer.removeSubrange(buffer.startIndex...nl)
            }
            for line in lines {
                guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                if let p = obj["path"] as? String { path = p; continue }
                let done = (obj["done"] as? NSNumber)?.doubleValue ?? 0
                // totals grow as files are discovered; measure against the repo size we already know
                let total = max((obj["total"] as? NSNumber)?.doubleValue ?? 0, expected)
                guard total > 0 else { continue }
                best = max(best, min(done / total, 0.99))
                let frac = best
                DispatchQueue.main.async {
                    guard let self, self.model.jobs.active(.mlx)?.started == nil,
                          self.model.jobs.update(jobID, { job in
                              job.fraction = frac
                              job.status = String(format: "Downloading %.1f / %.1f GB", frac * total / 1_073_741_824, total / 1_073_741_824)
                          }) else { return }
                    self.pushUpdate()
                }
            }
        }
        err.fileHandleForReading.readabilityHandler = { h in
            lock.lock()
            defer { lock.unlock() }
            guard !finished else { return }
            let chunk = h.availableData
            errTail.append(chunk)
            if errTail.count > 4096 { errTail = errTail.suffix(4096) }
        }
        p.terminationHandler = { [weak self] proc in
            out.fileHandleForReading.readabilityHandler = nil
            err.fileHandleForReading.readabilityHandler = nil
            lock.lock()
            finished = true
            buffer.append(out.fileHandleForReading.readDataToEndOfFile())
            errTail.append(err.fileHandleForReading.readDataToEndOfFile())
            let tail = String(decoding: buffer, as: UTF8.self)
            if path == nil, let last = tail.split(separator: "\n").last,
               let obj = try? JSONSerialization.jsonObject(with: Data(last.utf8)) as? [String: Any] {
                path = obj["path"] as? String
            }
            let completedPath = path
            let errText = String(decoding: errTail.suffix(4096), as: UTF8.self)
            lock.unlock()
            let status = proc.terminationStatus
            DispatchQueue.main.async {
                guard let self, self.model.jobs.active(.mlx)?.id == jobID
                else { return }  // cancelled or replaced
                self.mlxDownload = nil
                if status == 0, let path = completedPath {
                    self.loadMlxCached()
                    self.serveInMlx(path: path, repo: repo, server: server, download: jobID)
                } else if xet, proc.terminationReason == .exit {
                    self.model.jobs.update(jobID) { $0.status = "Retrying without Xet…" }
                    self.pushUpdate()
                    self.runMlxDownload(repo: repo, sizeGB: sizeGB, server: server, xet: false)
                } else {
                    let line = errText.split(separator: "\n").last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                    self.failJob(jobID, line.map { String($0).trimmingCharacters(in: .whitespaces) } ?? "Download failed")
                }
            }
        }
        do {
            try p.run()
            mlxDownload = p
        } catch {
            failJob(jobID, "No MLX Python at \(mlxBinDir) — set mlxBinDir (see README)")
        }
    }

    private func cancelMlxDownload() {
        mlxDownload?.terminate()
        mlxDownload = nil
    }

    /// Never replace an unowned process, even when its model and port match a saved slot.
    func serveInMlx(path: String, repo: String, server: String, download: UUID? = nil) {
        if let download {
            guard model.jobs.active(.mlx)?.id == download else { return }
        } else {
            guard canStart(.mlx) else { return }
            model.jobs.begin(HFJob(target: .mlx, model: repo, status: "Preparing MLX…"))
        }
        guard let jobID = model.jobs.active(.mlx)?.id else { return }
        let port = AppDelegate.panelMlxPort
        guard (1...65535).contains(port) else { failJob(jobID, "Choose a valid MLX port."); return }
        if let reason = portBlocker(port, for: .mlx) { failJob(jobID, reason); return }
        model.reservedMlxPort = port
        do { _ = try mlxFile.entries() } catch { failJob(jobID, error.localizedDescription); return }
        let previous = panelMlxProcess
        if model.mlxServers.contains(where: { $0.running && $0.port == port && (!$0.panel || previous?.isRunning != true || $0.pid != previous.map { Int($0.processIdentifier) }) }) {
            failJob(jobID, "Another server is using port \(port). Stop it before switching models.")
            return
        }
        model.jobs.update(jobID) { $0.status = "Preparing \(shortModelName(repo))…"; $0.fraction = nil }
        pushUpdate()
        if let previous, previous.isRunning { previous.terminate() }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline, previous?.isRunning == true { usleep(200_000) }
            let occupied = previous?.isRunning == true || !AppDelegate.listeningPids(port: port).isEmpty
            DispatchQueue.main.async {
                guard let self, self.model.jobs.active(.mlx)?.id == jobID else { return }
                guard !occupied else { self.failJob(jobID, "Port \(port) is still in use. Try again after the server stops."); return }
                let srv: MlxServerState
                do { srv = try self.writePanelMlxEntry(repo: repo, path: path, server: server, port: port) }
                catch { self.failJob(jobID, error.localizedDescription); return }
                self.notePanelIntent(.mlx, path)
                guard let process = self.launchMlx(srv) else { self.failJob(jobID, "Couldn’t start \(server). Check the MLX installation."); return }
                self.panelMlxProcess = process
                self.model.jobs.update(jobID) { $0.status = "Loading \(shortModelName(repo))…"; $0.started = Date() }
                self.pushUpdate()
                self.watchPanelMlx(jobID: jobID, port: port, path: path)
            }
        }
    }

    /// Replace the panel's entry in mlx_servers.json, keeping hand-written entries untouched.
    private func writePanelMlxEntry(repo: String, path: String, server: String, port: Int) throws -> MlxServerState {
        let binary = "\(mlxBinDir)/\(server)"
        let args = ["--model", path, "--port", "\(port)", "--host", "127.0.0.1"]
        try mlxFile.update { arr in
            arr.removeAll { $0["panel"] as? Bool == true }
            arr.append(["name": shortModelName(repo), "port": port, "binary": binary, "args": args,
                        "keep_running": false, "panel": true])
            return true
        }
        loadMlxConfig()
        refreshMlx()
        return model.mlxServers.first { $0.panel }
            ?? MlxServerState(name: shortModelName(repo), port: port, binary: binary, args: args, panel: true)
    }

    /// Wait for the requested model, not just the server's HTTP listener.
    private func watchPanelMlx(jobID: UUID, port: Int, path: String) {
        let deadline = Date().addingTimeInterval(300)
        Task { [weak self] in
            while true {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                let alive = await MainActor.run { () -> Bool? in
                    guard let self, self.model.jobs.active(.mlx)?.id == jobID else { return nil }
                    return self.panelMlxProcess?.isRunning ?? false
                }
                guard let alive else { return }
                if !alive || Date() > deadline {
                    let reason = alive ? "MLX hasn’t responded after five minutes. Check the server log."
                        : AppDelegate.lastLogLine(AppDelegate.mlxLogPath(port: port)) ?? "MLX stopped before it was ready."
                    await MainActor.run {
                        self?.failJob(jobID, reason)
                        self?.refreshMlx()
                    }
                    return
                }
                guard let url = URL(string: "http://127.0.0.1:\(port)") else { return }
                let profile = RuntimeProfile(id: "panel", engine: .mlx, endpoint: url, model: path)
                let observation = await RuntimeClient().observe(profile)
                if [.failed, .incompatible, .unauthorized].contains(observation.health) {
                    guard let self, self.model.jobs.active(.mlx)?.id == jobID else { return }
                    if self.panelMlxProcess?.isRunning == true { self.panelMlxProcess?.terminate() }
                    self.failJob(jobID, observation.message ?? "MLX couldn’t load the requested model.")
                    self.refreshMlx()
                    return
                }
                if observation.health == .ready {
                    await MainActor.run {
                        guard let self, self.panelMlxProcess?.isRunning == true,
                              self.model.jobs.update(jobID, { job in
                                  job.done = true; job.fraction = 1; job.status = "Ready on :\(port)"
                              }) else { return }
                        self.refreshMlx()
                    }
                    return
                }
            }
        }
    }

    /// Cancel an Ollama pull, or stop a Splash model that is still starting; clears a finished job.
    func cancelHFJob(_ id: UUID) {
        guard let job = model.jobs.all.first(where: { $0.id == id }) else { return }
        if !job.done, !job.failed {
            switch job.target {
            case .ollama:
                pullTask?.cancel()
            case .splash:
                if job.started != nil {
                    // A quick Cancel can precede the first process scan. The panel's
                    // private launchd label is authoritative even before a row appears.
                    let label = AppDelegate.panelSplashLabel
                    if let pid = AppDelegate.launchdPids()[label] {
                        stopSplash(SplashServerState(port: AppDelegate.panelSplashPort, label: label, pid: pid, model: job.model))
                    }
                }
            case .mlx:
                if mlxDownload != nil {
                    cancelMlxDownload()
                } else if job.started != nil, panelMlxProcess?.isRunning == true {
                    panelMlxProcess?.terminate()
                }
            }
        }
        model.jobs.clear(id)
        if job.isActive { store.log("cancel", ["backend": job.target.rawValue, "ref": job.model]) }
        pushUpdate()
    }

    nonisolated static func formatCount(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.0fK", Double(n) / 1_000) }
        return "\(n)"
    }

    nonisolated static func formatTokens(_ n: Int) -> String {
        n >= 1024 && n % 1024 == 0 ? "\(n / 1024)K" : "\(n)"
    }

    static func formatDuration(_ seconds: Int) -> String {
        if seconds >= 3600 {
            return String(format: "%dh%02dm", seconds / 3600, (seconds % 3600) / 60)
        }
        if seconds >= 60 {
            return String(format: "%dm%02ds", seconds / 60, seconds % 60)
        }
        return "\(seconds)s"
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

// MARK: - Library: models on disk, favorites, history

enum Backend: String, Codable {
    case ollama, mlx, splash, hf

    var title: String {
        switch self {
        case .ollama: return "Ollama"
        case .mlx: return "MLX"
        case .splash: return "Splash"
        case .hf: return "HF cache"
        }
    }
    var badge: String {
        switch self {
        case .ollama: return "O"
        case .mlx: return "M"
        case .splash: return "S"
        case .hf: return "H"
        }
    }
}

/// One copy of a model in one backend.
struct LibraryInstance {
    let backend: Backend
    /// Ollama name · MLX snapshot path · Splash model id · "org/repo:TAG" for a GGUF in the HF cache
    let ref: String
    var repo: String? = nil
    var repoDir: String? = nil         // HF cache folder (MLX, HF, Splash target)
    let weightsBytes: Double
    /// Physical files this copy needs on disk (blob path → bytes). Shared files appear in several instances.
    let files: [String: Double]
    var server: String? = nil          // MLX: mlx_lm.server or mlx_vlm.server
    var assembly: String? = nil        // Splash: .resolved/<sha>
    var links: [String] = []           // Splash: install links pointing at the assembly
    var sourceRepos: [String] = []     // Splash: target + draft repos it pins
    var languageOnly = false           // Splash: installed without the vision tower
    var engine: String? = nil          // Splash: "Splish" when installed in a Splish checkout
    var ggufPath: String? = nil
    var rapidCompatible = true

    var id: String { "\(backend.rawValue)|\(assembly ?? ref)" }
    /// Where this copy lives, as the user knows it ("Splish" rather than "Splash" for a checkout).
    var place: String { engine ?? backend.title }
}

/// A model as the user thinks of it: the same weights, wherever they are installed.
struct LibraryModel {
    let key: String
    var name: String
    var repo: String?
    var instances: [LibraryInstance]
    var sizeBytes: Double { instances.map(\.weightsBytes).max() ?? 0 }
}

/// One model whose weights sit on disk twice: once in Ollama's blobs, once in the HF cache.
struct DuplicateGroup {
    let key: String                    // library model key
    let name: String
    let bytes: Double                  // space a single copy would give back
    let ollamaNames: [String]          // Ollama models using the Ollama copy
    let hfUsers: [Backend]             // what uses the HF-cache copy (.splash, .mlx, or .hf = nothing else)

    /// The one-line fix, in plain words.
    var advice: String {
        if hfUsers.allSatisfy({ $0 == .hf }) { return "HF-cache copy isn't used by anything — delete it to free the space" }
        let users = hfUsers.filter { $0 != .hf }.map(\.title).joined(separator: " and ")
        return "Both copies in use: Ollama, and \(users) through the HF cache"
    }
}

struct LibrarySnapshot {
    var models: [LibraryModel]
    var diskBytes: Double              // every physical file counted once
    var duplicates: [DuplicateGroup]
    var freeBytes: Double
    var scannedAt: Date

    var duplicateBytes: Double { duplicates.reduce(0) { $0 + $1.bytes } }
    var instances: [LibraryInstance] { models.flatMap(\.instances) }
}

enum LibraryScanner {
    static var ollamaModelsDir: String {
        if let dir = ProcessInfo.processInfo.environment["OLLAMA_MODELS"], !dir.isEmpty { return dir }
        return AppPaths.expand("~/.ollama/models")
    }

    /// Repos in the HF cache that belong to other tools (speech, image models).
    static let nonLLM = "(?i)asr|tts|whisper|voice|audio|speech|parakeet|diariz|flux|qwen-image|chatterbox|timesfm|fish-audio"

    struct HubFile {
        let name: String       // path inside the snapshot
        let link: String       // snapshot symlink
        let blob: String       // resolved blob
        let bytes: Double
    }

    static func fileSize(_ path: String) -> Double {
        (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.doubleValue ?? 0
    }

    static func repoID(fromDir dir: String) -> String? {
        let name = (dir as NSString).lastPathComponent
        guard name.hasPrefix("models--") else { return nil }
        let rest = name.dropFirst(8)
        guard let sep = rest.range(of: "--") else { return nil }
        return rest[..<sep.lowerBound] + "/" + rest[sep.upperBound...]
    }

    static func repoDir(_ repo: String) -> String {
        "\(AppDelegate.hfHubDir)/models--\(repo.replacingOccurrences(of: "/", with: "--"))"
    }

    /// Every snapshot symlink in a cached repo, with the blob it points at.
    static func hubFiles(repoDir: String) -> [HubFile] {
        let fm = FileManager.default
        let snaps = "\(repoDir)/snapshots"
        var out: [HubFile] = []
        for snap in (try? fm.contentsOfDirectory(atPath: snaps)) ?? [] {
            let root = "\(snaps)/\(snap)"
            guard let walker = fm.enumerator(atPath: root) else { continue }
            while let rel = walker.nextObject() as? String {
                let link = "\(root)/\(rel)"
                guard (try? fm.attributesOfItem(atPath: link))?[.type] as? FileAttributeType == .typeSymbolicLink
                else { continue }
                let blob = (link as NSString).resolvingSymlinksInPath
                guard blob != link, fm.fileExists(atPath: blob) else { continue }
                out.append(HubFile(name: rel, link: link, blob: blob, bytes: fileSize(blob)))
            }
        }
        return out
    }

    static func newestSnapshot(repoDir: String) -> String? {
        let fm = FileManager.default
        let snaps = "\(repoDir)/snapshots"
        func modified(_ p: String) -> Date { (try? fm.attributesOfItem(atPath: p)[.modificationDate] as? Date) ?? .distantPast }
        return ((try? fm.contentsOfDirectory(atPath: snaps)) ?? []).map { "\(snaps)/\($0)" }.max { modified($0) < modified($1) }
    }

    /// "UD-Q4_K_M" from "…/model-UD-Q4_K_M-00001-of-00002.gguf"; nil for projectors, imatrix, MTP heads.
    static func ggufQuantTag(_ path: String) -> String? {
        let lower = path.lowercased()
        guard lower.hasSuffix(".gguf") else { return nil }
        let file = (lower as NSString).lastPathComponent
        if lower.contains("mmproj") || lower.contains("imatrix") || lower.hasPrefix("mtp/") || file.hasPrefix("mtp-") { return nil }
        var stem = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        stem = stem.replacingOccurrences(of: "-[0-9]{5}-of-[0-9]{5}$", with: "", options: .regularExpression)
        return stem.range(of: "(?i)(UD-)?([A-Z]*Q[0-9]+(_[A-Z0-9]+)*|BF16|F16|F32|[A-Z]*FP[0-9]+(_[A-Z0-9]+)*)$",
                          options: .regularExpression).map { String(stem[$0]) } ?? stem
    }

    /// A Splash assembly can also contain a drafter, a projector or split
    /// weights. Only expose one complete target already indexed in the HF cache.
    static func singleTarget(_ files: [String: Any], in snapshots: Set<String>) -> String? {
        var target: String?
        for (name, value) in files where name.hasPrefix("target/") && ggufQuantTag(name) != nil {
            guard target == nil, let path = (value as? [String: Any])?["path"] as? String,
                  snapshots.contains(path), ggufQuantTag((path as NSString).lastPathComponent) != nil,
                  path.range(of: #"-\d{5}-of-\d{5}\.gguf$"#, options: [.regularExpression, .caseInsensitive]) == nil else { return nil }
            target = path
        }
        return target
    }

    /// Splash install links: models/<org>/<repo:VARIANT> and .selections/<hash>.
    static func splashLinks() -> [String] {
        let fm = FileManager.default
        var links: [String] = []
        for dir in AppDelegate.splashModelRoots {
        for org in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where !org.hasPrefix(".") || org == ".selections" {
            let orgDir = "\(dir)/\(org)"
            for name in (try? fm.contentsOfDirectory(atPath: orgDir)) ?? [] where !name.hasPrefix(".") {
                let link = "\(orgDir)/\(name)"
                if (try? fm.attributesOfItem(atPath: link))?[.type] as? FileAttributeType == .typeSymbolicLink {
                    links.append(link)
                }
            }
        }
        }
        return links
    }

    /// Bytes of a file not shared with an APFS clone (a clone-merged twin costs nothing extra).
    static func privateBytes(_ path: String) -> Double {
        cloneInfo(path)?.privateBytes ?? fileSize(path)
    }

    /// APFS private size and clone family of a file (clones of one another share the clone ID).
    static func cloneInfo(_ path: String) -> (privateBytes: Double, cloneID: UInt64)? {
        var attrs = attrlist()
        attrs.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        attrs.forkattr = 0x0000_0108   // ATTR_CMNEXT_PRIVATESIZE | ATTR_CMNEXT_CLONEID, with FSOPT_ATTR_CMN_EXTENDED
        var buf = [UInt8](repeating: 0, count: 32)
        guard path.withCString({ getattrlist($0, &attrs, &buf, buf.count, 0x20) }) == 0 else { return nil }
        return buf.withUnsafeBytes {
            (Double($0.loadUnaligned(fromByteOffset: 4, as: Int64.self)), $0.loadUnaligned(fromByteOffset: 12, as: UInt64.self))
        }
    }

    /// Splash's prepared copies of model weights (one folder per tensor group). Splash and Splish
    /// share this cache. Not removed by Splash's own garbage collection.
    static let splashWeightCache = AppPaths.expand("~/Library/Caches/Splash/weights")

    /// One prepared entry. The engine finds entries by the content they were prepared from, so an
    /// install reuses an entry another install (or the other engine) prepared from the same files;
    /// `source` only names the install that prepared it first.
    struct PreparedEntry {
        let dir: String
        let group: String          // component + inputs: the same tensors, possibly prepared again in another format
        let source: String         // <assembly>/target/x.gguf or <assembly>/draft
        let blobs: Set<String>     // the model files it was prepared from
        let bytes: Double
    }

    /// Entry → model files, remembered for entries whose install is gone but whose weights another install still uses.
    static let preparedSourcesPath = "\(AppPaths.stateDir)/prepared-sources.json"

    static func preparedEntries() -> [PreparedEntry] {
        let fm = FileManager.default
        let known = readJSON(preparedSourcesPath) as? [String: [String]] ?? [:]
        var remembered: [String: [String]] = [:]
        var out: [PreparedEntry] = []
        for name in (try? fm.contentsOfDirectory(atPath: splashWeightCache)) ?? [] {
            let dir = "\(splashWeightCache)/\(name)"
            guard let text = try? String(contentsOfFile: "\(dir)/source", encoding: .utf8) else { continue }
            var fields: [String: String] = [:]
            for line in text.split(separator: "\n") {
                guard let sp = line.firstIndex(of: " ") else { continue }
                fields[String(line[..<sp])] = String(line[line.index(after: sp)...])
            }
            // entries of earlier versions hold just the source path on their first line
            guard let source = fields["source"] ?? text.split(separator: "\n").first.map(String.init).flatMap({ $0.hasPrefix("/") ? $0 : nil })
            else { continue }
            var blobs = Set<String>()
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: source, isDirectory: &isDir) {
                let files = isDir.boolValue
                    ? ((try? fm.contentsOfDirectory(atPath: source)) ?? []).map { "\(source)/\($0)" } : [source]
                for f in files where f.hasSuffix(".gguf") || f.hasSuffix(".safetensors") {
                    blobs.insert((f as NSString).resolvingSymlinksInPath)
                }
            } else if let paths = known[name] {
                blobs = Set(paths.filter { fm.fileExists(atPath: $0) })
            }
            if !blobs.isEmpty { remembered[name] = blobs.sorted() }
            let group = fields["component"].map { "\($0)|\(fields["inputs"] ?? "")" } ?? source
            out.append(PreparedEntry(dir: dir, group: group, source: source, blobs: blobs, bytes: fileSize("\(dir)/weights")))
        }
        if remembered != known, !LibraryStore.readOnly, !CommandLine.arguments.contains("--dump-library"),
           let data = try? JSONSerialization.data(withJSONObject: remembered, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) {
            try? data.write(to: URL(fileURLWithPath: preparedSourcesPath), options: .atomic)
        }
        return out
    }

    /// Every Splash and Splish install (resolved assembly folder) with the model files it links.
    static func assemblyBlobs() -> [String: Set<String>] {
        let hub = AppDelegate.hfHubDir
        var out: [String: Set<String>] = [:]
        for link in splashLinks() {
            let assembly = (link as NSString).resolvingSymlinksInPath
            guard out[assembly] == nil, let record = readJSON("\(assembly)/model.json") else { continue }
            var blobs = Set<String>()
            for entry in (record["files"] as? [String: Any] ?? [:]).values {
                guard let path = (entry as? [String: Any])?["path"] as? String, path.hasPrefix(hub + "/") else { continue }
                blobs.insert((path as NSString).resolvingSymlinksInPath)
            }
            out[assembly] = blobs
        }
        return out
    }

    /// Prepared weights each install uses (assembly → weights file → bytes): those it prepared, and
    /// those another install prepared from the same files, unless it prepared its own copy of them.
    static func preparedUsage(_ entries: [PreparedEntry], assemblies: [String: Set<String>]) -> [String: [String: Double]] {
        func owner(_ e: PreparedEntry) -> String? { assemblies.keys.first { e.source.hasPrefix($0 + "/") } }
        var ownGroups: [String: Set<String>] = [:]
        for e in entries { if let a = owner(e) { ownGroups[a, default: []].insert(e.group) } }
        var usage: [String: [String: Double]] = [:]
        for e in entries {
            let prepared = owner(e)
            for (a, blobs) in assemblies {
                let reused = !e.blobs.isEmpty && e.blobs.isSubset(of: blobs) && !(ownGroups[a]?.contains(e.group) ?? false)
                if prepared == a || reused { usage[a, default: [:]]["\(e.dir)/weights"] = e.bytes }
            }
        }
        return usage
    }

    /// Delete prepared entries no install in `assemblies` uses. Returns the bytes removed.
    @discardableResult
    static func removeUnusedPrepared(_ entries: [PreparedEntry], keeping assemblies: [String: Set<String>]) -> Double {
        let used = Set(preparedUsage(entries, assemblies: assemblies).values.flatMap(\.keys))
        var freed = 0.0
        for e in entries where !used.contains("\(e.dir)/weights") && e.dir.hasPrefix(splashWeightCache + "/") {
            removePreparedEntry(e.dir)
            freed += e.bytes
        }
        return freed
    }

    /// The entry's files are read-only; the folder is ours to remove.
    static func removePreparedEntry(_ dir: String) {
        let fm = FileManager.default
        for f in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] { chmod("\(dir)/\(f)", 0o600) }
        try? fm.removeItem(atPath: dir)
    }

    static func readJSON(_ path: String) -> [String: Any]? {
        FileManager.default.contents(atPath: path).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    static func scan(serverFor: (String?, Bool) -> String?) -> LibrarySnapshot {
        let fm = FileManager.default
        let hub = AppDelegate.hfHubDir
        var models: [String: LibraryModel] = [:]
        var order: [String] = []
        func add(_ key: String, name: String, repo: String?, _ inst: LibraryInstance) {
            if models[key] == nil {
                models[key] = LibraryModel(key: key, name: name, repo: repo, instances: [])
                order.append(key)
            }
            models[key]!.instances.append(inst)
        }

        // HF cache: every repo's files, and LFS blobs by sha256 (Ollama names its blobs the same way)
        var repoFiles: [(repo: String, dir: String, files: [HubFile])] = []
        var hfBlobBySha: [String: String] = [:]
        for name in ((try? fm.contentsOfDirectory(atPath: hub)) ?? []).sorted() where name.hasPrefix("models--") {
            let dir = "\(hub)/\(name)"
            guard let repo = repoID(fromDir: dir) else { continue }
            let files = hubFiles(repoDir: dir)
            repoFiles.append((repo, dir, files))
            for f in files {
                let sha = (f.blob as NSString).lastPathComponent
                if sha.count == 64 { hfBlobBySha[sha] = f.blob }
            }
        }

        // 1. Splash installs (they link into the HF cache; no weights of their own)
        var linksByAssembly: [String: [String]] = [:]
        for link in splashLinks() {
            linksByAssembly[(link as NSString).resolvingSymlinksInPath, default: []].append(link)
        }
        var splashBlobs = Set<String>()
        var snapshots = Set<String>()
        for (_, dir, files) in repoFiles {
            for f in files where f.name.lowercased().hasSuffix(".gguf") && f.blob.hasPrefix(dir + "/blobs/") && f.bytes > 0 {
                snapshots.insert(f.link)
            }
        }
        let prepared = preparedUsage(preparedEntries(), assemblies: assemblyBlobs())
        for (assembly, links) in linksByAssembly.sorted(by: { $0.key < $1.key }) {
            guard let record = readJSON("\(assembly)/model.json"), let id = record["model"] as? String else { continue }
            var files: [String: Double] = [:]
            var weights = 0.0
            let entries = record["files"] as? [String: Any] ?? [:]
            for (name, entry) in entries {
                guard let path = (entry as? [String: Any])?["path"] as? String, path.hasPrefix(hub + "/") else { continue }
                let blob = (path as NSString).resolvingSymlinksInPath
                let bytes = fileSize(blob)
                files[blob] = bytes
                if name.hasPrefix("target/") { weights += bytes }
            }
            splashBlobs.formUnion(files.keys)
            files.merge(prepared[assembly] ?? [:]) { a, _ in a }
            let sources = record["sources"] as? [String: Any] ?? [:]
            let repos = ["target", "draft"].compactMap { (sources[$0] as? [String: Any])?["repo"] as? String }
            let target = repos.first
            add(id.lowercased(), name: shortModelName(id), repo: target, LibraryInstance(
                backend: .splash, ref: id, repo: target, repoDir: target.map(repoDir), weightsBytes: weights,
                files: files, assembly: assembly, links: links.sorted(), sourceRepos: repos,
                languageOnly: record["vision_format"] as? String == "none",
                engine: AppDelegate.splashEngine(for: assembly) == "Splish" ? "Splish" : nil,
                ggufPath: singleTarget(entries, in: snapshots)))
        }

        // 2. HF cache: GGUF quants not installed in Splash, and MLX conversions
        for (repo, dir, files) in repoFiles {
            if repo.range(of: nonLLM, options: .regularExpression) != nil { continue }
            if files.contains(where: { splashBlobs.contains($0.blob) && !$0.name.lowercased().hasSuffix(".gguf") }) {
                continue  // a Splash draft model (DFlash), shown as part of its install
            }
            let ggufs = files.filter { $0.name.lowercased().hasSuffix(".gguf") }
            if !ggufs.isEmpty {
                var groups: [String: [HubFile]] = [:]
                for f in ggufs { if let tag = ggufQuantTag(f.name) { groups[tag, default: []].append(f) } }
                for (tag, group) in groups.sorted(by: { $0.key < $1.key }) {
                    if group.contains(where: { splashBlobs.contains($0.blob) }) { continue }
                    var gf: [String: Double] = [:]
                    for f in group { gf[f.blob] = f.bytes }
                    let ref = "\(repo):\(tag)"
                    add(ref.lowercased(), name: "\(shortModelName(repo)):\(tag)", repo: repo, LibraryInstance(
                        backend: .hf, ref: ref, repo: repo, repoDir: dir,
                        weightsBytes: gf.values.reduce(0, +), files: gf,
                        ggufPath: gf.count == 1 ? group.first?.link : nil))
                }
                continue
            }
            guard let snap = newestSnapshot(repoDir: dir), let cfg = readJSON("\(snap)/config.json") else { continue }
            let quantized = cfg["quantization"] != nil || cfg["quantization_config"] != nil
            guard quantized || repo.lowercased().contains("mlx") else { continue }
            let weights = files.filter { $0.name.hasSuffix(".safetensors") && $0.link.hasPrefix(snap + "/") }
            let type = cfg["model_type"] as? String
            let server = serverFor(type, cfg["vision_config"] != nil)
            guard !weights.isEmpty, server != nil || type == "embedding_gemma2" else { continue }
            var all: [String: Double] = [:]
            let blobsDir = "\(dir)/blobs"
            for b in (try? fm.contentsOfDirectory(atPath: blobsDir)) ?? [] {
                let path = "\(blobsDir)/\(b)"
                guard !b.hasSuffix(".incomplete"), files.contains(where: { $0.blob == path }) else { continue }
                all[path] = fileSize(path)
            }
            add(repo.lowercased(), name: shortModelName(repo), repo: repo, LibraryInstance(
                backend: .mlx, ref: snap, repo: repo, repoDir: dir,
                weightsBytes: weights.reduce(0) { $0 + $1.bytes }, files: all, server: server,
                rapidCompatible: RapidModel.supports(cfg)))
        }

        // 3. Ollama manifests: hf.co pulls and aliases merge with the HF entry they came from
        let ollama = ollamaModelsDir
        let manifests = "\(ollama)/manifests"
        var twins: [String: (ollamaBlob: String, hfBlob: String)] = [:]   // sha → the two physical copies
        if let walker = fm.enumerator(atPath: manifests) {
            while let rel = walker.nextObject() as? String {
                let parts = rel.split(separator: "/").map(String.init)
                guard parts.count == 4, let manifest = readJSON("\(manifests)/\(rel)"),
                      let layers = manifest["layers"] as? [[String: Any]] else { continue }
                let name = parts[0] == "registry.ollama.ai"
                    ? (parts[1] == "library" ? "\(parts[2]):\(parts[3])" : "\(parts[1])/\(parts[2]):\(parts[3])")
                    : "\(parts[0])/\(parts[1])/\(parts[2]):\(parts[3])"
                var files: [String: Double] = [:]
                var modelLayer: [String: Any]?
                for layer in layers + [manifest["config"] as? [String: Any] ?? [:]] {
                    guard let digest = layer["digest"] as? String else { continue }
                    let blob = "\(ollama)/blobs/\(digest.replacingOccurrences(of: ":", with: "-"))"
                    files[blob] = (layer["size"] as? NSNumber)?.doubleValue ?? fileSize(blob)
                    if (layer["mediaType"] as? String)?.hasSuffix("image.model") == true, modelLayer == nil { modelLayer = layer }
                }
                // GGUF models carry one image.model layer; MLX-format models carry many image.tensor layers
                let tensors = layers.filter { ($0["mediaType"] as? String)?.hasSuffix("image.tensor") == true }
                guard modelLayer != nil || !tensors.isEmpty else { continue }
                let sha = (modelLayer?["digest"] as? String).map { String($0.dropFirst("sha256:".count)) } ?? ""
                let weights = modelLayer.map { ($0["size"] as? NSNumber)?.doubleValue ?? 0 }
                    ?? tensors.reduce(0) { $0 + (($1["size"] as? NSNumber)?.doubleValue ?? 0) }
                var key = "ollama:\(name.lowercased())"
                var display = shortModelName(name)
                var repo: String?
                if name.hasPrefix("hf.co/") {
                    key = String(name.dropFirst(6)).lowercased()
                    repo = String(name.dropFirst(6).split(separator: ":").first ?? "")
                } else if let from = modelLayer?["from"] as? String, from.hasPrefix("hf.co/") {
                    key = String(from.dropFirst(6)).lowercased()
                    repo = String(from.dropFirst(6).split(separator: ":").first ?? "")
                } else if let blob = hfBlobBySha[sha],
                          let owner = order.first(where: { k in models[k]!.instances.contains { $0.files[blob] != nil } }) {
                    key = owner
                }
                if let existing = models[key] { display = existing.name; repo = repo ?? existing.repo }
                else if let repo, let tag = key.split(separator: ":").last { display = "\(shortModelName(repo)):\(tag.uppercased())" }
                if let hfBlob = hfBlobBySha[sha] {
                    twins[sha] = ("\(ollama)/blobs/sha256-\(sha)", hfBlob)
                }
                add(key, name: display, repo: repo, LibraryInstance(
                    backend: .ollama, ref: name, repo: repo, weightsBytes: weights, files: files))
            }
        }

        var unique: [String: Double] = [:]
        for m in models.values { for i in m.instances { for (p, b) in i.files { unique[p] = b } } }
        let free = (try? URL(fileURLWithPath: AppPaths.home)
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage.map(Double.init) ?? 0

        // Twins grouped per model; APFS clones share their blocks, so only private bytes count
        var duplicates: [String: DuplicateGroup] = [:]
        var cloneShared = 0.0
        for (_, t) in twins.sorted(by: { $0.key < $1.key }) {
            let bytes = min(privateBytes(t.ollamaBlob), privateBytes(t.hfBlob))
            cloneShared += fileSize(t.hfBlob) - bytes   // blocks both paths share are on disk once
            guard bytes > 64 * 1_048_576,
                  let m = models.values.first(where: { $0.instances.contains { $0.files[t.ollamaBlob] != nil } })
            else { continue }
            let ollamaNames = m.instances.filter { $0.backend == .ollama && $0.files[t.ollamaBlob] != nil }.map(\.ref)
            let hfUsers = m.instances.filter { $0.backend != .ollama && $0.files[t.hfBlob] != nil }.map(\.backend)
            let prior = duplicates[m.key]
            duplicates[m.key] = DuplicateGroup(
                key: m.key, name: m.name, bytes: (prior?.bytes ?? 0) + bytes,
                ollamaNames: Array(Set((prior?.ollamaNames ?? []) + ollamaNames)).sorted(),
                hfUsers: Array(Set((prior?.hfUsers ?? []) + hfUsers)).sorted { $0.rawValue < $1.rawValue })
        }
        return LibrarySnapshot(models: order.compactMap { models[$0] },
                               diskBytes: unique.values.reduce(0, +) - cloneShared,
                               duplicates: duplicates.values.sorted { $0.bytes > $1.bytes },
                               freeBytes: free, scannedAt: Date())
    }

    // MARK: delete

    enum DeleteError: LocalizedError {
        case failed(String)
        var errorDescription: String? { if case let .failed(s) = self { return s }; return nil }
    }

    /// Bytes that actually leave the disk when `targets` go: files no other copy still needs.
    static func bytesFreed(_ targets: [LibraryInstance], in snap: LibrarySnapshot) -> Double {
        let ids = Set(targets.map(\.id))
        var kept = Set<String>()
        for i in snap.instances where !ids.contains(i.id) { kept.formUnion(i.files.keys) }
        var gone: [String: Double] = [:]
        for t in targets { for (p, b) in t.files where !kept.contains(p) { gone[p] = b } }
        // APFS clones share blocks: those come back only when every clone of them goes
        var total = 0.0
        var families: [UInt64: (shared: Double, members: Int)] = [:]
        for (p, b) in gone {
            guard let c = cloneInfo(p), c.privateBytes < b - 1_048_576 else { total += b; continue }
            total += c.privateBytes
            let f = families[c.cloneID]
            families[c.cloneID] = (max(f?.shared ?? 0, b - c.privateBytes), (f?.members ?? 0) + 1)
        }
        for f in families.values where f.members > 1 { total += f.shared }
        return total
    }

    /// Splash's own pin owner: sha256 of the resolved install folder + link name (install/hub.py pin_owner).
    static func splashPinOwner(_ link: String) -> String {
        let parent = ((link as NSString).deletingLastPathComponent as NSString).resolvingSymlinksInPath
        let owner = "\(parent)/\((link as NSString).lastPathComponent)"
        return SHA256.hash(data: Data(owner.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func unlinkSplashInstall(_ inst: LibraryInstance) throws {
        let fm = FileManager.default
        guard let assembly = inst.assembly,
              let dir = AppDelegate.splashModelRoots.first(where: { assembly.hasPrefix($0 + "/.resolved/") }),
              readJSON("\(assembly)/model.json")?["model"] as? String == inst.ref,
              !inst.links.isEmpty, inst.links.allSatisfy({
                  $0.hasPrefix(dir + "/") && ($0 as NSString).resolvingSymlinksInPath == assembly
              }) else { throw DeleteError.failed("The Splash installation changed. Refresh and try again.") }

        // read while the install is still linked: entries prepared from it may serve another install too
        let entries = preparedEntries()
        var others = assemblyBlobs()
        let mine = Set(preparedUsage(entries, assemblies: others)[assembly]?.keys.map { $0 } ?? [])
        others.removeValue(forKey: assembly)

        for link in inst.links where link.hasPrefix(dir + "/") {
            let owner = splashPinOwner(link)
            for repo in inst.sourceRepos {
                let pins = "\(repoDir(repo))/refs/splash"
                try? fm.removeItem(atPath: "\(pins)/\(owner)")
                if ((try? fm.contentsOfDirectory(atPath: pins)) ?? []).isEmpty { try? fm.removeItem(atPath: pins) }
            }
            try fm.removeItem(atPath: link)
        }
        let metadata = readJSON("\(assembly)/model.json")?["metadata"] as? String
        try fm.removeItem(atPath: assembly)
        // this install's prepared weights, unless another install (or the other engine) uses them
        let kept = Set(preparedUsage(entries, assemblies: others).values.flatMap(\.keys))
        for weights in mine where !kept.contains(weights) {
            let entry = (weights as NSString).deletingLastPathComponent
            if entry.hasPrefix(splashWeightCache + "/") { removePreparedEntry(entry) }
        }
        if let metadata, !metadata.isEmpty, !metadata.contains("/"), metadata != ".", metadata != ".." {
            let inUse = ((try? fm.contentsOfDirectory(atPath: "\(dir)/.resolved")) ?? [])
                .compactMap { readJSON("\(dir)/.resolved/\($0)/model.json")?["metadata"] as? String }
            if !inUse.contains(metadata) { try? fm.removeItem(atPath: "\(dir)/.metadata/\(metadata)") }
        }
    }
}

/// Favorites and usage totals (library.json) plus an append-only event log (history.jsonl).
final class LibraryStore {
    struct Stats: Codable {
        var name: String?
        var favorite = false
        var favoritedAt: Date?
        var firstSeen: Date?
        var lastUsed: Date?
        var lastBackend: Backend?
        var lastRef: String?
        var loadCount = 0
        var secondsLoaded = 0.0
        var peakGB = 0.0
        var deletedAt: Date?
        var contextWindowTokens: Int?       // panel-managed loads only; nil = engine default
    }
    private struct File: Codable {
        var version = 1
        var models: [String: Stats] = [:]
    }

    static let dir = AppPaths.stateDir
    private let libraryPath = "\(LibraryStore.dir)/library.json"
    private let historyPath = "\(LibraryStore.dir)/history.jsonl"
    private(set) var models: [String: Stats] = [:]
    private(set) var readError: String?

    init() {
        if !LibraryStore.readOnly { try? FileManager.default.createDirectory(atPath: LibraryStore.dir, withIntermediateDirectories: true) }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        if FileManager.default.fileExists(atPath: libraryPath) {
            do {
                let file = try dec.decode(File.self, from: Data(contentsOf: URL(fileURLWithPath: libraryPath)))
                guard file.version == 1 else { throw ModelOperationError("Unsupported library version.") }
                models = file.models
            } catch {
                readError = "Can’t read library.json. Favorites and settings won’t be saved. Your file is unchanged."
            }
        }
        if !LibraryStore.readOnly { trimHistory() }
    }

    func stats(_ key: String) -> Stats? { models[key] }
    func isFavorite(_ key: String) -> Bool { models[key]?.favorite ?? false }
    var favorites: Set<String> { Set(models.filter { $0.value.favorite }.keys) }

    func update(_ key: String, name: String?, _ change: (inout Stats) -> Void) {
        var s = models[key] ?? Stats(firstSeen: Date())
        if let name { s.name = name }
        change(&s)
        models[key] = s
        save()
    }

    /// New models get a first-seen date so "unused for 30 days" means something.
    func noteSeen(_ keys: [(String, String)]) {
        var changed = false
        for (key, name) in keys where models[key] == nil {
            models[key] = Stats(name: name, firstSeen: Date())
            changed = true
        }
        if changed { save() }
    }

    /// Debug windows (`--window`) look but don't touch: no favorites, stats or history are written.
    static let readOnly = CommandLine.arguments.dropFirst().starts(with: ["--benchmark", "agents"]) ||
        CommandLine.arguments.contains { ["--window", "--dump-library", "--dump-engines", "--dump-runtimes"].contains($0) }

    func save() {
        guard !LibraryStore.readOnly, readError == nil else { return }
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(File(models: models)) {
            try? data.write(to: URL(fileURLWithPath: libraryPath), options: .atomic)
        }
    }

    func log(_ event: String, _ fields: [String: Any]) {
        guard !LibraryStore.readOnly else { return }
        var obj = fields
        obj["ev"] = event
        obj["t"] = ISO8601DateFormatter().string(from: Date())
        guard var line = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return }
        line.append(0x0A)
        if let h = FileHandle(forWritingAtPath: historyPath) {
            defer { try? h.close() }
            do { try h.seekToEnd(); try h.write(contentsOf: line) } catch { return }
        } else {
            FileManager.default.createFile(atPath: historyPath, contents: line)
        }
    }

    /// Keep 180 days of events, at most ~5 MB.
    private func trimHistory() {
        guard let text = try? String(contentsOfFile: historyPath, encoding: .utf8) else { return }
        let cutoff = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-180 * 86_400))
        var lines = text.split(separator: "\n").filter { line in
            guard let r = line.range(of: "\"t\":\"") else { return true }
            return line[r.upperBound...].prefix(20) >= cutoff.prefix(20)
        }
        var bytes = lines.reduce(0) { $0 + $1.utf8.count + 1 }
        while bytes > 5_000_000, !lines.isEmpty { bytes -= lines.removeFirst().utf8.count + 1 }
        let out = lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")
        if out.utf8.count != text.utf8.count { try? out.write(toFile: historyPath, atomically: true, encoding: .utf8) }
    }
}


// MARK: - Library actions, sessions, history

/// A model seen in memory, from the first poll that shows it until it has been gone for 5 s.
struct LiveSession {
    let key: String
    let name: String
    let backend: Backend
    let ref: String
    let start: Date
    var peakGB: Double
    var expiresAt: Date?
    var missingSince: Date?
}

/// JSON numbers like 0.3 instead of 0.29999999999999999.
func oneDecimal(_ x: Double) -> NSDecimalNumber { NSDecimalNumber(string: String(format: "%.1f", x)) }

struct RecentItem {
    let key: String
    let name: String
    let instance: LibraryInstance
    let lastUsed: Date?
    let favorite: Bool
}

extension AppDelegate {
    // MARK: scan

    func rescanLibrary() {
        guard !libraryScanInFlight else { libraryRescanQueued = true; return }
        libraryScanInFlight = true
        let types = mlxTypes
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let snap = LibraryScanner.scan { modelType, vision in
                AppDelegate.mlxServer(types: types, modelType: modelType, vision: vision)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.model.library = snap
                self.libraryScanInFlight = false
                self.store.noteSeen(snap.models.map { ($0.key, $0.name) })
                self.pushUpdate()
                if self.libraryRescanQueued {
                    self.libraryRescanQueued = false
                    self.rescanLibrary()
                }
            }
        }
    }

    /// The library entry a running model belongs to (falls back to the same naming rules before a scan).
    func libraryKey(_ backend: Backend, _ ref: String) -> (key: String, name: String) {
        let lower = ref.lowercased()
        for m in model.library?.models ?? [] {
            for i in m.instances where i.backend == backend {
                let match = backend == .mlx
                    ? (i.repoDir.map { ref.hasPrefix($0 + "/") || ref == $0 } ?? false)
                    : i.ref.lowercased() == lower
                if match { return (m.key, m.name) }
            }
        }
        switch backend {
        case .ollama:
            return ref.hasPrefix("hf.co/") ? (String(lower.dropFirst(6)), shortModelName(ref)) : ("ollama:\(lower)", shortModelName(ref))
        case .mlx:
            let dir = ref.components(separatedBy: "/snapshots/").first ?? ref
            let repo = LibraryScanner.repoID(fromDir: dir) ?? ref
            return (repo.lowercased(), shortModelName(repo))
        case .splash, .hf:
            return (lower, shortModelName(ref))
        }
    }

    func isFavorite(_ backend: Backend, _ ref: String) -> Bool {
        store.isFavorite(libraryKey(backend, ref).key)
    }

    func contextWindowTokens(for backend: Backend, ref: String) -> Int? {
        guard backend != .mlx else { return nil } // MLX's max-tokens is an output limit, not context.
        let key = libraryKey(backend, ref).key
        if let tokens = store.stats(key)?.contextWindowTokens { return tokens }
        // A GGUF loaded from the HF cache is served by Splash without a Splash install yet.
        return backend == .splash ? store.stats(libraryKey(.hf, ref).key)?.contextWindowTokens : nil
    }

    func setContextWindow(_ tokens: Int?, for model: LibraryModel) {
        store.update(model.key, name: model.name) { $0.contextWindowTokens = tokens }
        pushUpdate()
    }

    func toggleFavorite(key: String, name: String) {
        store.update(key, name: name) { s in
            s.favorite.toggle()
            s.favoritedAt = s.favorite ? Date() : nil
        }
        store.log(store.isFavorite(key) ? "favorite" : "unfavorite", ["key": key])
        pushUpdate()
    }

    func notePanelIntent(_ backend: Backend, _ ref: String?) {
        guard let ref else { return }
        panelIntents["\(backend.rawValue)|\(ref)"] = Date()
    }

    // MARK: sessions → history

    /// Diff what is in memory now against the last poll and record loads and unloads.
    func trackSessions() {
        let now = Date()
        var live: [String: (backend: Backend, ref: String, gb: Double, expires: Date?)] = [:]
        if model.ollamaUp {
            for m in model.loaded { live["ollama|\(m.name)"] = (.ollama, m.name, m.sizeGB, m.expiresAt) }
        }
        for s in model.mlxServers where s.running {
            if let p = s.modelPath {
                live["mlx|\(s.port)|\(s.pid ?? 0)|\(p)"] = (.mlx, p, s.weightsGB > 0 ? s.weightsGB : s.rssGB, nil)
            }
        }
        for s in model.splashServers where s.running && s.ready {
            if let m = s.model { live["splash|\(s.id)|\(s.pid ?? 0)|\(m)"] = (.splash, m, s.memGB, nil) }
        }

        for (id, v) in live {
            if var s = sessions[id] {
                s.peakGB = max(s.peakGB, v.gb)
                s.expiresAt = v.expires
                s.missingSince = nil
                sessions[id] = s
                continue
            }
            let (key, name) = libraryKey(v.backend, v.ref)
            let observed = now.timeIntervalSince(launchedAt) < 15
            let intent = "\(v.backend.rawValue)|\(v.ref)"
            let byPanel = panelIntents[intent].map { now.timeIntervalSince($0) < 900 } ?? false
            sessions[id] = LiveSession(key: key, name: name, backend: v.backend, ref: v.ref, start: now,
                                       peakGB: v.gb, expiresAt: v.expires)
            store.update(key, name: name) { st in
                st.lastUsed = now
                st.lastBackend = v.backend
                st.lastRef = v.ref
                st.deletedAt = nil
                if !observed { st.loadCount += 1 }
            }
            if !observed {
                store.log("load", ["key": key, "backend": v.backend.rawValue, "ref": v.ref,
                                   "by": byPanel ? "panel" : "external", "gb": oneDecimal(v.gb)])
            }
            panelIntents[intent] = nil
        }

        for (id, var s) in Array(sessions) where live[id] == nil {
            guard let since = s.missingSince else {
                s.missingSince = now
                sessions[id] = s
                continue
            }
            guard now.timeIntervalSince(since) > 5 else { continue }
            let duration = since.timeIntervalSince(s.start)
            let intent = "\(s.backend.rawValue)|\(s.ref)"
            let byPanel = panelIntents[intent].map { now.timeIntervalSince($0) < 120 } ?? false
            let idle = s.expiresAt.map { $0.timeIntervalSince(since) < 10 } ?? false
            store.update(s.key, name: s.name) { st in
                st.lastUsed = since
                st.secondsLoaded += duration
                st.peakGB = max(st.peakGB, s.peakGB)
            }
            store.log("unload", ["key": s.key, "backend": s.backend.rawValue, "ref": s.ref,
                                 "by": byPanel ? "panel" : (idle ? "idle" : "external"),
                                 "durationS": Int(duration), "peakGB": oneDecimal(s.peakGB)])
            sessions[id] = nil
            panelIntents[intent] = nil
        }
    }

    /// Downloads and model starts started from the panel, logged once per state change.
    func logJobTransitions() {
        for job in model.jobs.all { logTransition(job) }
        if model.jobs.active(.splash) == nil && model.pendingSplashStart == nil { model.reservedSplashPort = nil }
        if model.jobs.active(.mlx) == nil { model.reservedMlxPort = nil }
    }

    private func logTransition(_ job: HFJob) {
        let state = "\(job.id)|\(job.done)|\(job.failed)|\(job.started != nil)"
        let previous = lastJobLogged[job.target] ?? ""
        guard state != previous else { return }
        let firstSight = !previous.hasPrefix("\(job.id)|")
        lastJobLogged[job.target] = state
        let fields: [String: Any] = ["backend": job.target.rawValue.lowercased(), "ref": job.model]
        if job.failed {
            var f = fields
            f["error"] = job.status
            store.log(job.started != nil || job.target == .splash ? "load_fail" : "download_fail", f)
        } else if job.done {
            store.log(job.target == .ollama ? "download_done" : "serve_ready", fields)
            rescanLibrary()
        } else if firstSight {
            store.log(job.target == .splash ? "serve_start" : "download_start", fields)
        } else if job.target == .mlx, job.started != nil {
            store.log("download_done", fields)
        }
    }

    // MARK: recent

    /// Models already represented by a runtime row, including servers still loading weights.
    /// Keep the session debounce, but do not wait for Splash's ready status to hide RECENT.
    func liveKeys() -> Set<String> {
        var keys = Set(sessions.values.map(\.key))
        for model in model.loaded { keys.insert(libraryKey(.ollama, model.name).key) }
        for server in model.mlxServers where server.running {
            if let path = server.modelPath { keys.insert(libraryKey(.mlx, path).key) }
        }
        for server in model.splashServers where server.running {
            if let ref = server.model ?? server.agentModel { keys.insert(libraryKey(.splash, ref).key) }
        }
        // An advertised model on a router or another computer isn't a local load.
        for profile in runtimeHub.profiles where profile.isLocal {
            for ref in runtimeHub.observations[profile.id]?.loaded ?? [] { keys.insert(ref.lowercased()) }
            if profile.engine != .omlx, let path = profile.model, runtimeHub.pid(profile.id) != nil {
                for item in model.library?.models ?? [] where item.instances.contains(where: { $0.references(path) }) {
                    keys.insert(item.key)
                }
            }
        }
        if let api = localAPI.model {
            for item in model.library?.models ?? [] where item.instances.contains(where: { $0.usesDigest(api.digest) }) {
                keys.insert(item.key)
            }
        }
        return keys
    }

    /// The copy to load by default: the one used last, else Ollama → MLX → Splash → HF cache.
    func preferredInstance(_ m: LibraryModel) -> LibraryInstance? {
        let st = store.stats(m.key)
        if let b = st?.lastBackend, let r = st?.lastRef,
           let i = m.instances.first(where: { $0.backend == b && ($0.ref == r || (b == .mlx && r.hasPrefix(($0.repoDir ?? "\u{0}") + "/"))) }) {
            return i
        }
        for b in [Backend.ollama, .mlx, .splash, .hf] {
            if let i = m.instances.first(where: { $0.backend == b }) { return i }
        }
        return nil
    }

    /// Favorites, then recent models on disk, excluding running and starting instances.
    func recentItems() -> [RecentItem] {
        guard let snap = model.library else { return [] }
        let live = liveKeys()
        let byKey = Dictionary(snap.models.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        func item(_ key: String) -> RecentItem? {
            guard !live.contains(key), let m = byKey[key], let inst = preferredInstance(m) else { return nil }
            let st = store.stats(key)
            return RecentItem(key: key, name: m.name, instance: inst, lastUsed: st?.lastUsed, favorite: st?.favorite ?? false)
        }
        let favs = store.models.filter { $0.value.favorite }
            .sorted { ($0.value.lastUsed ?? .distantPast, $1.key) > ($1.value.lastUsed ?? .distantPast, $0.key) }
            .compactMap { item($0.key) }
        let recents = store.models.filter { !$0.value.favorite && $0.value.lastUsed != nil }
            .sorted { $0.value.lastUsed! > $1.value.lastUsed! }
            .compactMap { item($0.key) }
            .prefix(3)
        return Array((favs + recents).prefix(6))
    }

    // MARK: load

    func loadInstance(_ inst: LibraryInstance) {
        switch inst.backend {
        case .ollama:
            loadModel(inst.ref)
        case .mlx:
            serveInMlx(path: inst.ref, repo: inst.repo ?? shortModelName(inst.ref), server: inst.server ?? "mlx_lm.server")
        case .splash:
            loadSplashModel(inst.ref, languageOnly: inst.languageOnly, engine: inst.place)
        case .hf:
            serveInSplash(inst.ref)
        }
    }

    /// Explicit context overrides use the panel slot; saved LaunchAgent arguments stay untouched.
    /// Without an override, reuse the user's saved launch profile as before.
    func loadSplashModel(_ id: String, languageOnly: Bool, engine: String) {
        if contextWindowTokens(for: .splash, ref: id) == nil,
           let agent = model.splashServers.first(where: {
            $0.label != nil && $0.label != AppDelegate.panelSplashLabel && $0.engine == engine && $0.agentModel?.lowercased() == id.lowercased()
        }) {
            startSplash(agent)
        } else {
            serveInSplash(id, languageOnly: languageOnly, engine: engine)
        }
    }

    // MARK: delete

    /// Why a copy can't be deleted right now, or nil.
    func deleteBlocker(_ inst: LibraryInstance) -> String? {
        if let tuningJob = model.tuningJob { return "\(tuningJob) — wait for it to finish." }
        if preparingModel { return "Wait for the model launch check to finish." }
        if model.deleting { return "Another deletion is in progress." }
        if localAPI.busy || localAPI.model.map({ inst.usesDigest($0.digest) }) == true { return "The local API is using a model. Unload it first." }
        if let reason = runtimeHub.deletionBlocker(for: inst) { return reason }
        if model.jobs.busy || model.pendingSplashStart != nil || !model.pendingLoads.isEmpty {
            return "Wait for the current model operation to finish."
        }
        if model.engineJobs.values.contains(where: { !$0.failed }) { return "Wait for engine maintenance to finish." }
        switch inst.backend {
        case .ollama:
            if !model.ollamaUp { return "Ollama isn't running — start it to delete" }
            if model.loaded.contains(where: { $0.name == inst.ref }) { return "Loaded in Ollama — eject it first" }
        case .mlx:
            guard let dir = inst.repoDir else { return nil }
            let location = ModelLocation(repo: inst.repo, directory: dir)
            if let s = model.mlxServers.first(where: { $0.running && location.matches($0.modelPath) }) {
                return "Served by MLX on :\(s.port) — stop it first"
            }
            if let s = model.mlxServers.first(where: { $0.configured && !$0.panel && location.matches($0.modelPath) }) {
                return "Pinned by “\(s.name)” in mlx_servers.json"
            }
        case .splash:
            let id = inst.ref.lowercased()
            if let s = model.splashServers.first(where: { $0.running && ($0.model ?? $0.agentModel)?.lowercased() == id }) {
                return "Served by Splash on :\(s.port) — stop it first"
            }
            if let s = model.splashServers.first(where: {
                $0.label != nil && $0.label != AppDelegate.panelSplashLabel && $0.agentModel?.lowercased() == id
            }) {
                return "Used by LaunchAgent \(s.label!)"
            }
        case .hf:
            break
        }
        return nil
    }

    /// Delete copies of a model. Ollama deletes through its API (it keeps blobs other tags use);
    /// HF cache files go only when no remaining copy links them.
    func deleteFromLibrary(_ targets: [LibraryInstance], key: String, name: String,
                           completion: @escaping (String?) -> Void) {
        guard let snap = model.library else { completion("Library not scanned yet"); return }
        guard !targets.isEmpty, targets.allSatisfy({ target in snap.instances.contains { $0.id == target.id && $0.files == target.files } }) else {
            completion("The Library changed. Check the model and try again."); return
        }
        if let blocker = targets.compactMap(deleteBlocker).first { completion(blocker); return }
        model.deleting = true
        let config = mlxFile
        let profiles = runtimeHub.file
        pushUpdate()
        let freed = LibraryScanner.bytesFreed(targets, in: snap)
        let ids = Set(targets.map(\.id))
        var kept = Set<String>()
        for i in snap.instances where !ids.contains(i.id) { kept.formUnion(i.files.keys) }
        var hubGone = Set<String>()
        for t in targets where t.backend != .ollama {
            for path in t.files.keys where !kept.contains(path) && !path.hasPrefix(LibraryScanner.splashWeightCache + "/") {
                hubGone.insert(path)
            }
        }
        let allGone = snap.models.first { $0.key == key }.map { $0.instances.allSatisfy { ids.contains($0.id) } } ?? true
        let base = ollamaBase

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var failure: String?
            do {
                try LibraryScanner.checkRuntimeReferences(targets, file: profiles)
                for target in targets where target.backend == .mlx {
                    guard let dir = target.repoDir else { throw ModelOperationError("Unknown model folder.") }
                    let location = ModelLocation(repo: target.repo, directory: dir)
                    let configured = try config.entries().contains { row in
                        row["panel"] as? Bool != true && location.matches(AppPaths.flag("--model", in: row["args"] as? [String] ?? []))
                    }
                    guard !configured, let running = MlxProcess.discover(), !running.contains(where: { location.matches($0.path) }) else {
                        throw ModelOperationError("MLX is using this model or its status couldn’t be verified.")
                    }
                }
                let ollama = targets.filter { $0.backend == .ollama }
                if targets.contains(where: { $0.backend != .ollama }) {
                    try LibraryScanner.withStoreLocks(AppDelegate.splashModelRoots) {
                        try LibraryScanner.verifySharedFiles(targets: targets, removing: hubGone)
                        for t in ollama { try AppDelegate.ollamaDelete(t.ref, base: base) }
                        for t in targets where t.backend == .splash { try LibraryScanner.unlinkSplashInstall(t) }
                        try LibraryScanner.removeHubBlobs(hubGone)
                    }
                } else {
                    for t in ollama { try AppDelegate.ollamaDelete(t.ref, base: base) }
                }
            } catch { failure = error.localizedDescription }
            DispatchQueue.main.async {
                guard let self else { return }
                self.model.deleting = false
                self.store.log(failure == nil ? "delete" : "delete_fail", [
                    "key": key, "backends": targets.map(\.backend.rawValue), "refs": targets.map(\.ref),
                    "freedGB": failure == nil ? oneDecimal(freed / 1_073_741_824) as Any : NSNull(), "error": failure ?? NSNull(),
                ])
                if failure == nil, allGone { self.store.update(key, name: name) { $0.deletedAt = Date() } }
                if failure == nil, targets.contains(where: { $0.backend == .mlx }) { self.dropPanelMlxEntry(for: targets) }
                self.refreshOllama()
                self.loadMlxCached()
                self.loadSplashInstalled()
                self.rescanLibrary()
                completion(failure)
            }
        }
    }

    nonisolated static func ollamaDelete(_ name: String, base: String) throws {
        guard let url = URL(string: "\(base)/api/delete") else { throw ModelOperationError("Check the Ollama address.") }
        var req = URLRequest(url: url, timeoutInterval: 60)
        req.httpMethod = "DELETE"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["model": name])
        let done = DispatchSemaphore(value: 0)
        var status = 0
        var message = ""
        URLSession.shared.dataTask(with: req) { data, resp, err in
            status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            message = err?.localizedDescription
                ?? data.flatMap { (try? JSONSerialization.jsonObject(with: $0) as? [String: Any])?["error"] as? String } ?? ""
            done.signal()
        }.resume()
        done.wait()
        guard status == 200 else {
            throw LibraryScanner.DeleteError.failed("Ollama couldn't delete \(name)" + (message.isEmpty ? " (HTTP \(status))" : ": \(message)"))
        }
    }

    /// The panel's MLX slot shouldn't point at a model that is gone.
    private func dropPanelMlxEntry(for targets: [LibraryInstance]) {
        let removed = targets.filter { $0.backend == .mlx }.compactMap(\.repoDir)
        do {
            try mlxFile.update { rows in
                let count = rows.count
                rows.removeAll { row in
                    guard row["panel"] as? Bool == true, let args = row["args"] as? [String],
                          let path = AppPaths.flag("--model", in: args) else { return false }
                    return removed.contains { path.hasPrefix($0 + "/") }
                }
                return count != rows.count
            }
        } catch { report(error.localizedDescription); return }
        loadMlxConfig()
        refreshMlx()
    }
}


// MARK: - Engines: install, update, remove

enum EngineKind: String, CaseIterable {
    case ollama = "Ollama", splash = "Splash", splish = "Splish", mlx = "MLX"

    /// Release notes or project page, for the ⋯ menu.
    var homepage: String {
        switch self {
        case .ollama: return "https://github.com/ollama/ollama/releases"
        case .splash: return "https://github.com/incoai/splash/releases"
        case .splish: return "https://github.com/publicExcess/splish/commits"
        case .mlx: return "https://github.com/ml-explore/mlx-lm/releases"
        }
    }
    /// One line for an engine that isn't installed.
    var blurb: String {
        switch self {
        case .ollama: return "Runs GGUF models from its own library"
        case .splash: return "Inco's local inference engine, with speculative decoding"
        case .splish: return "Legacy M5 fork on hiatus · use Splash for new models"
        case .mlx: return "mlx-lm and mlx-vlm servers in a Python environment"
        }
    }
}

struct EngineState {
    enum Method { case app, homebrew, release, git, venv, other }
    let kind: EngineKind
    var installed = false
    var method: Method = .other
    var version: String?                     // Splish: short commit · MLX: mlx-lm
    var extra: String?                       // Splish: commit date · MLX: the other packages
    var root: String?                        // shown, and revealed in Finder
    var trash: [String] = []                 // what Remove moves to the Trash
    var bytes: Double = 0
    var behind = 0                           // Splish: commits behind its upstream, as of the last fetch
    var packages: [String: String] = [:]     // MLX: package → installed version
    var latest: String?                      // newest release · Splish: upstream commit
    var latestPackages: [String: String] = [:]

    /// Installed in a way the panel knows how to update and remove.
    var managed: Bool { installed && method != .other }

    var updateAvailable: Bool {
        guard managed else { return false }
        switch kind {
        case .splish: return behind > 0
        case .mlx: return !newerPackages.isEmpty
        default: return latest.flatMap { l in version.map { EngineScanner.isNewer(l, than: $0) } } ?? false
        }
    }

    var newerPackages: [String: String] {
        latestPackages.filter { name, v in packages[name].map { EngineScanner.isNewer(v, than: $0) } ?? false }
    }

    /// "1.3.1", "3 new commits", "mlx-lm 0.32.0"
    var updateText: String? {
        guard updateAvailable else { return nil }
        switch kind {
        case .splish: return behind == 1 ? "1 new commit" : "\(behind) new commits"
        case .mlx:
            let newer = newerPackages
            let lead = newer["mlx-lm"].map { ("mlx-lm", $0) } ?? newer.sorted { $0.key < $1.key }.first.map { ($0.key, $0.value) }
            guard let lead else { return nil }
            return "\(lead.0) \(lead.1)" + (newer.count > 1 ? " +\(newer.count - 1)" : "")
        default: return latest
        }
    }
}

/// An install, update or removal in progress, shown in that engine's row.
struct EngineJob {
    let id = UUID()
    let kind: EngineKind
    let action: String                       // "Updating", "Installing", "Removing"
    let usesHomebrew: Bool
    var step: String
    var failed = false
    var error: String?
}

/// What removing an engine does, worked out before the user confirms.
struct EngineRemovalPlan {
    var root: String?
    var storeRemoval: StoreRemoval?
    var replacement: String?
    var agentPaths: [String] = []
    var trash: [String] = []
    var trashBytes: Double = 0
    var preparedBytes: Double = 0            // prepared weights no remaining install uses
    var installs = 0                         // models linked in its own store (the files stay)
    var switched: [String] = []              // LaunchAgents moved to the other engine
    var broken: [String] = []                // LaunchAgents that will stop working
    var notes: [String] = []
}

enum EngineScanner {
    static let home = AppPaths.home
    static let path = "\(AppPaths.home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    static let ollamaApps = ["/Applications/Ollama.app", "\(AppPaths.home)/Applications/Ollama.app"]
    static let ollamaTeam = "3MU9H2V9Y9"     // Ollama's Developer ID: updates must carry the same signature
    static var splishInstallDir: String { "\(home)/splish" }
    static var mlxInstallVenv: String { "\(home)/.venv-mlx" }
    static var splashDataDir: String { "\(home)/Library/Application Support/Splash" }

    /// A command's trimmed output, or "" when it fails.
    static func run(_ exe: String, _ args: [String]) -> String {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: exe)
        task.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = path
        env["GIT_TERMINAL_PROMPT"] = "0"
        task.environment = env
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { return "" }
        return (String(data: data, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isNewer(_ a: String, than b: String) -> Bool {
        func parts(_ s: String) -> [Int] { s.split { !$0.isNumber }.map { Int($0) ?? 0 } }
        let x = parts(a), y = parts(b)
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }

    static func tilde(_ p: String) -> String { p.hasPrefix(home + "/") ? "~" + p.dropFirst(home.count) : p }

    static func diskBytes(_ paths: [String]) -> Double {
        let paths = paths.filter { FileManager.default.fileExists(atPath: $0) }
        guard !paths.isEmpty else { return 0 }
        let total = run("/usr/bin/du", ["-sck"] + paths).split(separator: "\n").last?.split(separator: "\t").first
        return (total.flatMap { Double($0) } ?? 0) * 1024
    }

    /// The release folder a `splash` wrapper script runs, regardless of its version or location.
    static func releaseRoot(wrapper: String, home: String = EngineScanner.home) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: wrapper),
              attrs[.type] as? FileAttributeType == .typeRegular, ((attrs[.size] as? NSNumber)?.intValue ?? 0) < 4096,
              let text = try? String(contentsOfFile: wrapper, encoding: .utf8),
              let r = text.range(of: #"[^"'\s]+/install/launcher\.py"#, options: .regularExpression) else { return nil }
        let root = String(text[r].dropLast("/install/launcher.py".count))
            .replacingOccurrences(of: "${HOME}", with: home).replacingOccurrences(of: "$HOME", with: home)
        return FileManager.default.fileExists(atPath: "\(root)/release.json") ? root : nil
    }

    /// "/opt/homebrew/Cellar/<name>/<version>" for a command Homebrew installed.
    static func cellar(_ real: String, _ name: String) -> (root: String, version: String)? {
        guard let r = real.range(of: "/Cellar/\(name)/"),
              let v = real[r.upperBound...].split(separator: "/").first else { return nil }
        return (String(real[..<r.upperBound]) + v, String(v))
    }

    static func scan(splishRoot: String?, mlxBinDir: String) -> [EngineKind: EngineState] {
        let fm = FileManager.default
        var out: [EngineKind: EngineState] = [:]

        var o = EngineState(kind: .ollama)
        if let app = ollamaApps.first(where: { fm.fileExists(atPath: $0) }) {
            o.installed = true; o.method = .app; o.root = app; o.trash = [app]
            o.version = NSDictionary(contentsOfFile: "\(app)/Contents/Info.plist")?["CFBundleShortVersionString"] as? String
        } else if let cli = AppPaths.firstExecutable(["/opt/homebrew/bin/ollama", "/usr/local/bin/ollama"]) {
            o.installed = true
            if let c = cellar((cli as NSString).resolvingSymlinksInPath, "ollama") {
                o.method = .homebrew; o.root = c.root; o.version = c.version
            } else {
                o.root = cli
                o.version = run(cli, ["--version"]).split(separator: " ").last.map(String.init)
            }
        }
        out[.ollama] = o

        var s = EngineState(kind: .splash)
        let cli = AppDelegate.splashCLI
        if fm.isExecutableFile(atPath: cli) {
            s.installed = true
            if let c = cellar((cli as NSString).resolvingSymlinksInPath, "splash") {
                s.method = .homebrew; s.root = c.root; s.version = c.version
            } else if let root = releaseRoot(wrapper: cli) {
                s.method = .release; s.root = root; s.trash = [root, cli]
                s.version = LibraryScanner.readJSON("\(root)/release.json")?["version"] as? String
            } else {
                s.root = cli
            }
            if s.version == nil { s.version = run(cli, ["--version"]).split(separator: " ").last.map(String.init) }
        }
        out[.splash] = s

        var p = EngineState(kind: .splish)
        if let root = splishRoot {
            p.installed = true; p.method = .git; p.root = root; p.trash = [root]
            let head = run("/usr/bin/git", ["-C", root, "log", "-1", "--format=%h %cs"]).split(separator: " ")
            p.version = head.first.map(String.init)
            p.extra = head.count > 1 ? String(head[1]) : nil
            p.behind = Int(run("/usr/bin/git", ["-C", root, "rev-list", "--count", "HEAD..@{u}"])) ?? 0
            let upstream = run("/usr/bin/git", ["-C", root, "rev-parse", "--short", "@{u}"])
            p.latest = upstream.isEmpty ? nil : upstream
        }
        out[.splish] = p

        var m = EngineState(kind: .mlx)
        let venv = (mlxBinDir as NSString).deletingLastPathComponent
        if fm.isExecutableFile(atPath: "\(mlxBinDir)/python") {
            m.installed = true
            m.root = venv
            // only a real venv is the panel's to update and remove
            if fm.fileExists(atPath: "\(venv)/pyvenv.cfg") { m.method = .venv; m.trash = [venv] }
            // dist-info folders name each package and version without starting Python
            for lib in (try? fm.contentsOfDirectory(atPath: "\(venv)/lib")) ?? [] where lib.hasPrefix("python") {
                for d in (try? fm.contentsOfDirectory(atPath: "\(venv)/lib/\(lib)/site-packages")) ?? [] where d.hasSuffix(".dist-info") {
                    let stem = d.dropLast(".dist-info".count)
                    guard let dash = stem.lastIndex(of: "-") else { continue }
                    let name = stem[..<dash].lowercased().replacingOccurrences(of: "_", with: "-")
                    if ["mlx-lm", "mlx-vlm", "mlx"].contains(name) { m.packages[name] = String(stem[stem.index(after: dash)...]) }
                }
            }
            m.version = m.packages["mlx-lm"] ?? m.packages["mlx-vlm"]
            m.extra = m.packages.filter { $0.key != "mlx-lm" }.sorted { $0.key < $1.key }
                .map { "\($0.key) \($0.value)" }.joined(separator: " · ")
        }
        out[.mlx] = m

        for (k, st) in out where st.installed {
            out[k]?.bytes = diskBytes(st.method == .homebrew ? [st.root].compactMap { $0 } : st.trash)
        }
        return out
    }

    static func fetchJSON(_ url: String) -> [String: Any]? {
        guard let u = URL(string: url) else { return nil }
        var req = URLRequest(url: u, timeoutInterval: 15)
        req.setValue("LocalAIManager", forHTTPHeaderField: "User-Agent")
        var result: [String: Any]?
        let done = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            if (resp as? HTTPURLResponse)?.statusCode == 200, let data {
                result = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            }
            done.signal()
        }.resume()
        done.wait()
        return result
    }

    /// Latest release tag on GitHub, without a leading "v".
    static func latestRelease(_ k: EngineKind) -> String? {
        let repo: String
        switch k {
        case .ollama: repo = "ollama/ollama"
        case .splash: repo = "incoai/splash"
        default: return nil
        }
        guard let tag = fetchJSON("https://api.github.com/repos/\(repo)/releases/latest")?["tag_name"] as? String else { return nil }
        return tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
    }

    /// Newest versions upstream (network). Splish fetches its remote; `scan` then counts the new commits.
    static func checkLatest(_ engines: [EngineKind: EngineState]) -> EngineUpdateCheck {
        var releases: [String: String] = [:]
        for k in [EngineKind.ollama, .splash] { if let v = latestRelease(k) { releases[k.rawValue] = v } }
        var splishCommit: String?
        if let p = engines[.splish], p.installed, let root = p.root {
            let sha = run("/bin/sh", ["-c", #"cd "$1" && /usr/bin/git fetch --quiet && /usr/bin/git rev-parse --verify '@{u}'"#, "sh", root])
            if !sha.isEmpty { splishCommit = sha }
        }
        var packages: [String: String] = [:]
        for name in engines[.mlx]?.packages.keys.sorted() ?? [] {
            if let v = (fetchJSON("https://pypi.org/pypi/\(name)/json")?["info"] as? [String: Any])?["version"] as? String {
                packages[name] = v
            }
        }
        return EngineUpdateCheck(releases: releases, packages: packages, splishCommit: splishCommit)
    }
}

/// Shell scripts for installs and updates. "==> " lines become the step shown in the engine's row.
enum EngineScripts {
    /// Exit 75 only for live processes. A scheduler deferral is not a failed install.
    static let automaticGuard = #"""
    set -eu
    [ -d "$LAM_ROOT" ] && [ ! -L "$LAM_ROOT" ] || { echo "Installation changed. Refresh Engines."; exit 1; }
    idle() {
      if /usr/bin/pgrep "$@" >/dev/null; then exit 75; else [ "$?" = 1 ] || exit 1; fi
    }
    case "$LAM_AUTO" in
      Ollama) idle -ix ollama ;;
      Splash|Splish) idle -f 'server/server\.py|install/launcher\.py serve|[ -]m server\.server( |$)|/(splash|splish) serve' ;;
      MLX) idle -f 'mlx_v?lm[./]server(\.py)?( |$)' ;;
    esac
    """#

    /// $1 version, $2 path of the `splash` command. Unpacks ~/splash-<version> and points the command at it.
    static let splashRelease = #"""
    set -eu
    v="$1"; wrapper="$2"; dest="$HOME/splash-$v"
    if [ -n "${LAM_AUTO:-}" ]; then
      [ -f "$wrapper" ] && [ ! -L "$wrapper" ] || exit 1
      original=$(/usr/bin/shasum -a 256 "$wrapper")
    fi
    [ ! -e "$dest" ] && [ ! -L "$dest" ] || { echo "$dest already exists. Move it aside first."; exit 1; }
    tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
    url="https://github.com/incoai/splash/releases/download/$v/splash-$v-arm64-macos26.tar.gz"
    echo "==> Downloading Splash $v"
    curl -fL --no-progress-meter -o "$tmp/splash.tar.gz" "$url"
    curl -fsSL -o "$tmp/splash.sha256" "$url.sha256"
    echo "==> Verifying the download"
    want=$(awk '{print $1}' "$tmp/splash.sha256"); got=$(shasum -a 256 "$tmp/splash.tar.gz" | awk '{print $1}')
    [ -n "$want" ] && [ "$want" = "$got" ] || { echo "Checksum mismatch: the download is damaged"; exit 1; }
    echo "==> Unpacking"
    tar -xzf "$tmp/splash.tar.gz" -C "$tmp"
    src=$(find "$tmp" -mindepth 1 -maxdepth 1 -type d -name 'splash-*' | head -1)
    [ -n "$src" ] && [ -f "$src/release.json" ] && [ -x "$src/engine/splash" ] && [ -f "$src/install/launcher.py" ] \
      || { echo "The archive doesn't look like a Splash release"; exit 1; }
    echo "==> Checking Splash"
    "$src/python/bin/python3" -B "$src/install/launcher.py" --version
    mkdir -p "$(dirname "$wrapper")"
    cat > "$tmp/wrapper" <<EOF
    #!/bin/sh
    export PYTHONDONTWRITEBYTECODE=1
    exec "\$HOME/splash-$v/python/bin/python3" -u "\$HOME/splash-$v/install/launcher.py" "\$@"
    EOF
    chmod 755 "$tmp/wrapper"
    echo "==> Pointing the splash command at $v"
    if [ -n "${LAM_AUTO:-}" ]; then
      idle -f 'server/server\.py|install/launcher\.py serve|[ -]m server\.server( |$)|/(splash|splish) serve'
      [ "$(/usr/bin/shasum -a 256 "$wrapper")" = "$original" ] || { echo "Splash changed during download"; exit 1; }
      [ "$(/usr/bin/plutil -extract version raw -o - "$src/release.json")" = "$v" ] || { echo "Unexpected Splash version"; exit 1; }
    fi
    mv "$src" "$dest"
    if ! "$dest/python/bin/python3" -B "$dest/install/launcher.py" --version || ! mv "$tmp/wrapper" "$wrapper"; then
      mv "$dest" "$tmp/failed"
      exit 1
    fi
    """#

    static let splishBuild = #"""
    xcrun -sdk macosx -f clang++ >/dev/null 2>&1 || { echo "Splish builds from source: install Xcode first"; exit 1; }
    if ! xcrun -sdk macosx metal --version >/dev/null 2>&1; then
      [ -z "${LAM_AUTO:-}" ] || { echo "Install the Metal toolchain before updating Splish"; exit 1; }
      echo "==> Downloading Xcode's Metal toolchain"
      xcodebuild -downloadComponent MetalToolchain
    fi
    echo "==> Building"
    make -j4
    echo "==> Setting up its Python environment"
    make install-environment
    """#

    /// $1 checkout
    static let splishUpdate = #"""
    set -eu
    cd "$1"
    echo "==> Pulling changes"
    if [ -n "${LAM_AUTO:-}" ]; then
      upstream=$(/usr/bin/git rev-parse --abbrev-ref --symbolic-full-name '@{u}')
      remote=$(/usr/bin/git remote get-url "${upstream%%/*}" | /usr/bin/tr '[:upper:]' '[:lower:]')
      case "${remote%.git}" in
        https://github.com/publicexcess/splish|git@github.com:publicexcess/splish) ;;
        *) echo "Update custom Splish remotes manually."; exit 1 ;;
      esac
      changes=$(/usr/bin/git status --porcelain)
      [ -z "$changes" ] || { echo "Local Splish changes. Update manually."; exit 1; }
      [ "$(/usr/bin/git rev-parse --short HEAD)" = "$LAM_INSTALLED" ] && [ "$(/usr/bin/git rev-parse --verify '@{u}')" = "$2" ] || exit 1
      /usr/bin/xcrun -sdk macosx metal --version >/dev/null 2>&1 || { echo "Install the Metal toolchain first"; exit 1; }
      /usr/bin/git merge --ff-only "$2"
    else
      git pull --ff-only
    fi
    """# + "\n" + splishBuild

    /// $1 where to clone
    static let splishInstall = "set -eu\necho \"==> Cloning Splish\"\ngit clone https://github.com/publicExcess/splish.git \"$1\"\ncd \"$1\"\n" + splishBuild

    /// $1 version, $2 where the app goes, $3 the Team ID it must be signed with.
    static let ollamaApp = #"""
    set -eu
    v="$1"; dest="$2"; team="$3"
    tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
    echo "==> Downloading Ollama $v"
    curl -fL --no-progress-meter -o "$tmp/Ollama.zip" "https://github.com/ollama/ollama/releases/download/v$v/Ollama-darwin.zip"
    echo "==> Verifying the signature"
    ditto -x -k "$tmp/Ollama.zip" "$tmp/x"
    app="$tmp/x/Ollama.app"
    codesign --verify --deep --strict "$app"
    signer=$(codesign -dv "$app" 2>&1 | sed -n 's/^TeamIdentifier=//p')
    [ "$signer" = "$team" ] || { echo "Signed by $signer, not Ollama ($team): not installing"; exit 1; }
    if [ -n "${LAM_AUTO:-}" ]; then
      [ "$(/usr/bin/plutil -extract CFBundleShortVersionString raw -o - "$app/Contents/Info.plist")" = "$v" ] || { echo "Unexpected Ollama version"; exit 1; }
    elif pgrep -xq Ollama || pgrep -fq 'ollama serve'; then
      echo "==> Quitting Ollama"
      osascript -e 'quit app "Ollama"' >/dev/null 2>&1 || true
      i=0; while pgrep -xq Ollama && [ $i -lt 40 ]; do sleep 0.5; i=$((i+1)); done
      pkill -x Ollama 2>/dev/null || true
      pkill -f 'Ollama.app/Contents/Resources/ollama serve' 2>/dev/null || true
      sleep 1
    fi
    echo "==> Installing"
    ditto "$app" "$tmp/staged.app"
    if [ -n "${LAM_AUTO:-}" ]; then
      idle -ix ollama
      [ "$(/usr/bin/plutil -extract CFBundleShortVersionString raw -o - "$dest/Contents/Info.plist")" = "$LAM_INSTALLED" ] || { echo "Ollama changed during download"; exit 1; }
    fi
    if [ -e "$dest" ]; then mv "$dest" "$tmp/Ollama-previous.app"; fi
    if ! mv "$tmp/staged.app" "$dest" || { [ -z "${LAM_AUTO:-}" ] && ! open -a "$dest"; }; then
      if [ -e "$dest" ]; then mv "$dest" "$tmp/failed.app"; fi
      if [ -e "$tmp/Ollama-previous.app" ]; then
        mv "$tmp/Ollama-previous.app" "$dest" || { trap - EXIT; echo "Previous version saved in $tmp"; exit 1; }
      fi
      exit 1
    fi
    """#

    /// $1 the venv's bin folder, then the packages to upgrade.
    static let mlxUpdate = #"""
    set -eu
    bin="$1"; shift
    if [ -n "${LAM_AUTO:-}" ]; then
      [ -f "$LAM_ROOT/pyvenv.cfg" ] && [ -x "$bin/python" ] || { echo "MLX environment changed"; exit 1; }
      export PIP_NO_INPUT=1 PIP_ONLY_BINARY=:all: UV_NO_BUILD=1
    fi
    echo "==> Updating $*"
    if [ -x "$bin/pip" ]; then
      "$bin/python" -m pip install --upgrade "$@"
    else
      uv=$(command -v uv || true)
      [ -n "$uv" ] || { echo "This environment has no pip, and uv isn't installed"; exit 1; }
      "$uv" pip install --python "$bin/python" --upgrade "$@"
    fi
    """#

    /// $1 the venv to create.
    static let mlxInstall = #"""
    set -eu
    venv="$1"
    [ ! -e "$venv" ] || { echo "$venv already exists"; exit 1; }
    echo "==> Creating a Python environment"
    if command -v uv >/dev/null 2>&1; then
      uv venv --python 3.12 "$venv"
      echo "==> Installing mlx-lm and mlx-vlm"
      uv pip install --python "$venv/bin/python" mlx-lm mlx-vlm huggingface_hub
    else
      py=$(command -v python3.12 || command -v python3.13 || command -v python3)
      "$py" -m venv "$venv"
      echo "==> Installing mlx-lm and mlx-vlm"
      "$venv/bin/python" -m pip install --upgrade pip mlx-lm mlx-vlm huggingface_hub
    fi
    """#

    /// $@ the brew arguments.
    static let brew = #"""
    set -eu
    brew=$(command -v brew || true)
    if [ -n "${LAM_AUTO:-}" ]; then
      brew="${LAM_ROOT%%/Cellar/*}/bin/brew"
      export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_UPGRADE=1
    fi
    [ -n "$brew" ] || { echo "Homebrew isn't installed"; exit 1; }
    echo "==> brew $*"
    "$brew" "$@"
    """#
}

extension LibraryScanner {
    /// Prepared weights that go with a model store: those its installs use and no install elsewhere
    /// needs, plus — when no engine will be left to use them — entries nothing uses at all.
    static func preparedGoing(with store: String, lastEngine: Bool) -> [PreparedEntry] {
        let entries = preparedEntries()
        let all = assemblyBlobs()
        let remaining = all.filter { !$0.key.hasPrefix(store + "/") }
        let usage = preparedUsage(entries, assemblies: all)
        let mine = Set(all.keys.filter { $0.hasPrefix(store + "/") }.flatMap { usage[$0]?.keys.map { $0 } ?? [] })
        let kept = Set(preparedUsage(entries, assemblies: remaining).values.flatMap(\.keys))
        return entries.filter {
            let w = "\($0.dir)/weights"
            return !kept.contains(w) && (mine.contains(w) || lastEngine) && $0.dir.hasPrefix(splashWeightCache + "/")
        }
    }

    /// The installs in one Splash or Splish model store, enough to remove them.
    static func splashInstalls(in store: String) -> [LibraryInstance] {
        var linksByAssembly: [String: [String]] = [:]
        for link in splashLinks() where link.hasPrefix(store + "/") {
            linksByAssembly[(link as NSString).resolvingSymlinksInPath, default: []].append(link)
        }
        return linksByAssembly.sorted { $0.key < $1.key }.compactMap { assembly, links in
            guard let record = readJSON("\(assembly)/model.json"), let id = record["model"] as? String else { return nil }
            let sources = record["sources"] as? [String: Any] ?? [:]
            let repos = ["target", "draft"].compactMap { (sources[$0] as? [String: Any])?["repo"] as? String }
            return LibraryInstance(backend: .splash, ref: id, weightsBytes: 0, files: [:],
                                   assembly: assembly, links: links, sourceRepos: repos)
        }
    }
}

extension AppDelegate {
    // MARK: engines

    static func engineLogPath(_ kind: EngineKind) -> String {
        "\(AppPaths.logPrefix)-engine-\(kind.rawValue.lowercased()).log"
    }
    var enginesCheckedAt: Date? { UserDefaults.standard.object(forKey: "enginesCheckedAt") as? Date }

    func enginesStale(hours: Double) -> Bool {
        enginesCheckedAt.map { Date().timeIntervalSince($0) > hours * 3600 } ?? true
    }

    /// Find what's installed (local only: files, git, du), then merge the last known latest versions.
    func rescanEngines(then: (() -> Void)? = nil) {
        if let then { engineScanCompletions.append(then) }
        if engineScanInFlight {
            engineRescanQueued = true
            return
        }
        engineScanInFlight = true
        AppDelegate.splishRoot = AppDelegate.findSplishRoot(hint: AppDelegate.splishRoot)
        let root = AppDelegate.splishRoot
        let bin = mlxBinDir
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var found = EngineScanner.scan(splishRoot: root, mlxBinDir: bin)
            let installations = RuntimeCatalog.discover(home: AppPaths.home, mlxBinDir: bin, splishRoot: root)
            DispatchQueue.main.async {
                guard let self else { return }
                self.engineScanInFlight = false
                if self.engineRescanQueued {
                    self.engineRescanQueued = false
                    self.rescanEngines()
                    return
                }
                let releases = UserDefaults.standard.dictionary(forKey: "engineLatest") as? [String: String] ?? [:]
                for k in [EngineKind.ollama, .splash] { found[k]?.latest = releases[k.rawValue] }
                found[.mlx]?.latestPackages = UserDefaults.standard.dictionary(forKey: "engineLatestPackages") as? [String: String] ?? [:]
                self.model.engines = found
                self.runtimeHub.setInstallations(installations, native: found)
                self.model.enginesScannedAt = Date()
                self.pushUpdate()
                let completions = self.engineScanCompletions
                self.engineScanCompletions.removeAll()
                completions.forEach { $0() }
            }
        }
    }

    /// Ask GitHub, PyPI and Splish's remote for newer versions.
    func checkEngineUpdates() {
        guard !model.engineChecking else { return }
        model.engineChecking = true
        pushUpdate()
        let engines = model.engines
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let found = EngineScanner.checkLatest(engines)
            DispatchQueue.main.async {
                guard let self else { return }
                let d = UserDefaults.standard
                var releases = d.dictionary(forKey: "engineLatest") as? [String: String] ?? [:]
                releases.merge(found.releases) { _, new in new }
                d.set(releases, forKey: "engineLatest")
                if !found.packages.isEmpty { d.set(found.packages, forKey: "engineLatestPackages") }
                // a check that reached nothing doesn't count as checked
                if !found.releases.isEmpty || !found.packages.isEmpty || found.splishCommit != nil { d.set(Date(), forKey: "enginesCheckedAt") }
                self.rescanEngines { [weak self] in
                    guard let self else { return }
                    self.model.engineChecking = false
                    self.automaticUpdates.receive(found, scanned: self.model.engines)
                    self.processAutomaticUpdates()
                    self.pushUpdate()
                }
            }
        }
    }

    /// Whether an engine is serving now, in a few words.
    func engineUse(_ k: EngineKind) -> (running: Bool, text: String) {
        switch k {
        case .ollama:
            guard model.ollamaUp else { return (false, "not running") }
            return (true, model.loaded.isEmpty ? "running" : "\(model.loaded.count) loaded")
        case .splash, .splish:
            let servers = model.splashServers.filter { $0.running && $0.engine == k.rawValue }
            guard let s = servers.first else { return (false, "idle") }
            return (true, servers.count > 1 ? "\(servers.count) servers running" : "serving \(s.shortName)")
        case .mlx:
            let n = model.mlxServers.filter(\.running).count
            return n == 0 ? (false, "idle") : (true, n == 1 ? "1 server running" : "\(n) servers running")
        }
    }

    /// Why an engine can't be installed, updated or removed right now, or nil.
    func engineBlocker(_ k: EngineKind, removing: Bool, ignoring jobID: UUID? = nil) -> String? {
        if let job = model.tuningJob { return "\(job) — wait for it to finish." }
        if model.deleting { return "A model is being deleted" }
        if localAPI.phase != .stopped { return "Stop the local API before changing engine installations." }
        if packageOperation != nil { return "Wait for llama.cpp maintenance to finish." }
        if runtimeHub.busyLocally { return "A local server operation is in progress" }
        if let root = model.engines[k]?.root, let profile = runtimeHub.profiles.first(where: { profile in
            guard profile.isLocal else { return false }
            return [profile.executable, profile.model].compactMap { $0 }.contains { path in
                path == root || path.hasPrefix(root + "/")
            }
        }) { return "Used by server profile “\(profile.id)”" }
        if k == .ollama, !model.pendingLoads.isEmpty { return "Ollama is changing loaded models" }
        if k == .splash || k == .splish, model.pendingSplashStart != nil { return "A saved server is starting" }
        if let j = model.engineJobs[k], !j.failed, j.id != jobID {
            return "\(j.action) \(k.rawValue) — wait for it to finish"
        }
        if k == .splash || k == .splish {
            let other: EngineKind = k == .splash ? .splish : .splash
            if let j = model.engineJobs[other], !j.failed, removing || j.action == "Removing" {
                return "\(j.action) \(other.rawValue) — shared models and background servers must finish first"
            }
        }
        if model.engines[k]?.method == .homebrew {
            for other in EngineKind.allCases where other != k {
                if let j = model.engineJobs[other], !j.failed, j.usesHomebrew {
                    return "Homebrew is \(j.action.lowercased()) \(other.rawValue) — wait for its package-manager lock"
                }
            }
        }
        if model.jobs.running.contains(where: { $0.conflicts(with: k) }) {
            return "A download or model start is in progress"
        }
        switch k {
        case .splash, .splish:
            if engineUse(k).running { return "\(k.rawValue) is serving a model — stop it first" }
        case .mlx:
            if engineUse(.mlx).running { return "MLX servers are running — stop them first" }
        case .ollama:
            break
        }
        return nil
    }

    private func beginEngineJob(_ k: EngineKind, action: String, step: String) -> EngineJob? {
        guard engineBlocker(k, removing: action == "Removing") == nil else { return nil }
        let job = EngineJob(kind: k, action: action, usesHomebrew: model.engines[k]?.method == .homebrew, step: step)
        model.engineJobs[k] = job
        pushUpdate()
        return job
    }

    /// Runs an install or update script; its "==> " lines become the step in the engine's row.
    func runEngineScript(_ k: EngineKind, action: String, script: String, args: [String],
                         jobID reservedID: UUID? = nil, automatic: AutomaticEngineUpdate? = nil, done: ((Bool) -> Void)? = nil) {
        let jobID: UUID
        if let reservedID {
            guard let job = model.engineJobs[k], job.id == reservedID, !job.failed else { return }
            if let blocker = engineBlocker(k, removing: false, ignoring: reservedID) {
                model.engineJobs[k]?.failed = true
                model.engineJobs[k]?.error = blocker
                pushUpdate()
                done?(false)
                return
            }
            jobID = reservedID
            model.engineJobs[k]?.step = "Starting…"
            pushUpdate()
        } else {
            var lease: FileHandle?
            if let automatic {
                guard automatic.kind == k, let state = model.engines[k], automatic.matches(state),
                      automaticUpdates.isEnabled(state), automaticUpdates.active == nil,
                      let handle = try? BenchmarkHistory(directory: URL(fileURLWithPath: AppPaths.stateDir)).claim() else { return }
                lease = handle
            }
            guard let job = beginEngineJob(k, action: action, step: "Starting…") else { return }
            if let automatic, let lease { automaticUpdates.started(automatic, lease: lease) }
            jobID = job.id
        }
        let logPath = AppDelegate.engineLogPath(k)
        FileManager.default.createFile(atPath: logPath, contents: Data())
        let log = FileHandle(forWritingAtPath: logPath)
        log?.write(Data("\(action) \(k.rawValue) — \(Date())\n".utf8))
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        let preflight = automatic == nil ? "" : EngineScripts.automaticGuard + "\n"
        task.arguments = ["-c", preflight + script, "sh"] + args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = EngineScanner.path
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["LAM_AUTO"] = automatic?.kind.rawValue
        env["LAM_ROOT"] = automatic?.root
        env["LAM_INSTALLED"] = automatic?.installed
        if automatic != nil { task.standardInput = FileHandle.nullDevice }
        task.environment = env
        task.currentDirectoryURL = URL(fileURLWithPath: AppPaths.home)
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        let outputLock = NSLock()
        var outputClosed = false
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            outputLock.lock()
            defer { outputLock.unlock() }
            guard !outputClosed else { return }
            let data = handle.availableData
            guard !data.isEmpty else { return }
            log?.write(data)
            let step = String(decoding: data, as: UTF8.self).split(separator: "\n")
                .last { $0.hasPrefix("==> ") }.map { String($0.dropFirst(4)) }
            guard let step else { return }
            DispatchQueue.main.async {
                guard let self, self.model.engineJobs[k]?.id == jobID,
                      self.model.engineJobs[k]?.failed == false else { return }
                self.model.engineJobs[k]?.step = step
                self.pushUpdate()
            }
        }
        task.terminationHandler = { [weak self] t in
            pipe.fileHandleForReading.readabilityHandler = nil
            outputLock.lock()
            outputClosed = true
            log?.write(pipe.fileHandleForReading.readDataToEndOfFile())
            try? log?.close()
            outputLock.unlock()
            DispatchQueue.main.async {
                guard let self, self.model.engineJobs[k]?.id == jobID else { return }
                let ok = t.terminationStatus == 0
                let deferred = automatic != nil && t.terminationReason == .exit && t.terminationStatus == 75
                let failure: String? = ok ? nil : (AppDelegate.lastEngineLogLine(k) ?? "exit status \(t.terminationStatus)")
                self.model.engineJobs[k]?.step = "Refreshing engine details…"
                done?(ok)
                if k == .mlx {
                    self.mlxTypes = self.readMlxTypes()
                    self.loadMlxCached()
                    self.rescanLibrary()
                }
                self.pushUpdate()
                self.refreshAll()
                self.rescanEngines { [weak self] in
                    guard let self, self.model.engineJobs[k]?.id == jobID else { return }
                    let verified = ok && (automatic.map { plan in self.model.engines[k].map(plan.reachedTarget) == true } ?? true)
                    if let automatic {
                        self.automaticUpdates.finished(k, success: verified, deferred: deferred)
                        if verified, k == .splash, automatic.method == .release,
                           self.model.engines[k]?.root == "\(AppPaths.home)/splash-\(automatic.target)",
                           FileManager.default.fileExists(atPath: automatic.root + "/release.json") {
                            try? FileManager.default.trashItem(at: URL(fileURLWithPath: automatic.root), resultingItemURL: nil)
                        }
                    }
                    if !deferred { self.store.log("engine", ["engine": k.rawValue, "action": action, "ok": verified]) }
                    if verified || deferred {
                        self.model.engineJobs[k] = nil
                    } else {
                        self.model.engineJobs[k]?.failed = true
                        self.model.engineJobs[k]?.error = failure ?? "Couldn’t confirm the new version. Review the installation."
                    }
                    self.pushUpdate()
                }
            }
        }
        do { try task.run() } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            outputLock.lock()
            outputClosed = true
            try? log?.close()
            outputLock.unlock()
            guard model.engineJobs[k]?.id == jobID else { return }
            if automatic != nil { automaticUpdates.finished(k, success: false) }
            model.engineJobs[k]?.failed = true
            model.engineJobs[k]?.error = error.localizedDescription
            pushUpdate()
            done?(false)
        }
    }

    static func lastEngineLogLine(_ kind: EngineKind) -> String? {
        guard let text = try? String(contentsOfFile: engineLogPath(kind), encoding: .utf8) else { return nil }
        return text.split(whereSeparator: { $0 == "\n" || $0 == "\r" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last { !$0.isEmpty && !$0.hasPrefix("==> ") }
    }

    /// The latest release, from the last check or asked for now.
    private func withLatest(_ k: EngineKind, action: String, _ go: @escaping (String, UUID) -> Void) {
        guard let job = beginEngineJob(k, action: action, step: "Looking up the latest release…") else { return }
        if let v = model.engines[k]?.latest { go(v, job.id); return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let v = EngineScanner.latestRelease(k)
            DispatchQueue.main.async {
                guard let self, self.model.engineJobs[k]?.id == job.id,
                      self.model.engineJobs[k]?.failed == false else { return }
                guard let v else {
                    self.model.engineJobs[k]?.failed = true
                    self.model.engineJobs[k]?.error = "Couldn't reach GitHub for the latest release"
                    self.pushUpdate()
                    return
                }
                go(v, job.id)
            }
        }
    }

    func installOrUpdateEngine(_ k: EngineKind) {
        guard let st = model.engines[k], engineBlocker(k, removing: false) == nil else { return }
        let action = st.installed ? "Updating" : "Installing"
        switch k {
        case .ollama:
            if st.method == .homebrew {
                runEngineScript(k, action: action, script: EngineScripts.brew, args: ["upgrade", "ollama"])
                return
            }
            let dest = st.root ?? EngineScanner.ollamaApps[0]
            withLatest(k, action: action) { [weak self] v, jobID in
                self?.runEngineScript(k, action: action, script: EngineScripts.ollamaApp,
                                     args: [v, dest, EngineScanner.ollamaTeam], jobID: jobID)
            }
        case .splash:
            if st.method == .homebrew {
                runEngineScript(k, action: action, script: EngineScripts.brew, args: ["upgrade", "incoai/tap/splash"])
                return
            }
            let old = st.method == .release ? st.root : nil
            withLatest(k, action: action) { [weak self] v, jobID in
                self?.runEngineScript(k, action: action, script: EngineScripts.splashRelease,
                                     args: [v, AppDelegate.splashCLI], jobID: jobID) { ok in
                    // the release it replaced goes to the Trash once the new one answers
                    guard ok, let old, old != "\(AppPaths.home)/splash-\(v)",
                          FileManager.default.fileExists(atPath: "\(old)/release.json") else { return }
                    try? FileManager.default.trashItem(at: URL(fileURLWithPath: old), resultingItemURL: nil)
                }
            }
        case .splish:
            if st.installed, let root = st.root {
                runEngineScript(k, action: action, script: EngineScripts.splishUpdate, args: [root])
            } else {
                runEngineScript(k, action: action, script: EngineScripts.splishInstall, args: [EngineScanner.splishInstallDir]) { [weak self] ok in
                    guard ok else { return }
                    AppDelegate.splishRoot = AppDelegate.findSplishRoot(hint: EngineScanner.splishInstallDir)
                    self?.loadSplashAgents()
                }
            }
        case .mlx:
            if st.installed, let root = st.root {
                let names = ["mlx-lm", "mlx-vlm", "mlx"].filter { st.packages[$0] != nil }
                runEngineScript(k, action: action, script: EngineScripts.mlxUpdate, args: ["\(root)/bin"] + names)
            } else {
                let venv = EngineScanner.mlxInstallVenv
                runEngineScript(k, action: action, script: EngineScripts.mlxInstall, args: [venv]) { ok in
                    if ok { UserDefaults.standard.set("\(venv)/bin", forKey: "mlxBinDir") }
                }
            }
        }
    }

    /// LaunchAgents (path, label) whose program is this engine's command.
    private func engineAgents(_ k: EngineKind) -> [(path: String, label: String, plist: [String: Any])] {
        guard k == .splash || k == .splish else { return [] }
        var out: [(String, String, [String: Any])] = []
        for agent in AppPaths.userAgents() {
            let path = agent.path, label = agent.label, plist = agent.plist
            guard let command = AppPaths.agentCommand(plist) else { continue }
            let exe = command.exe
            guard command.args.first == "serve", exe.hasPrefix("/") else { continue }
            let managed = k == .splash ? AppDelegate.splashCLI : AppDelegate.splishRoot.map { "\($0)/splish" }
            if let managed, (exe as NSString).resolvingSymlinksInPath == (managed as NSString).resolvingSymlinksInPath {
                out.append((path, label, plist))
            }
        }
        return out
    }

    /// The command that takes over this engine's LaunchAgents, if the other engine is installed.
    private func replacementCommand(for k: EngineKind) -> String? {
        switch k {
        case .splash: return model.engines[.splish]?.installed == true ? AppDelegate.splishRoot.map { "\($0)/splish" } : nil
        case .splish: return model.engines[.splash]?.installed == true ? AppDelegate.splashCLI : nil
        default: return nil
        }
    }

    func planEngineRemoval(_ k: EngineKind, completion: @escaping (EngineRemovalPlan) -> Void) {
        guard let st = model.engines[k] else { return }
        var plan = EngineRemovalPlan()
        plan.root = st.root
        plan.replacement = replacementCommand(for: k)
        plan.trash = st.trash
        plan.trashBytes = st.bytes
        let agents = engineAgents(k)
        plan.agentPaths = agents.map(\.path)
        if plan.replacement != nil { plan.switched = agents.map(\.label) } else { plan.broken = agents.map(\.label) }
        switch k {
        case .ollama:
            plan.notes.append("Quits Ollama")
            let ollama = model.library?.instances.filter { $0.backend == .ollama } ?? []
            var blobs: [String: Double] = [:]
            for i in ollama { blobs.merge(i.files) { a, _ in a } }
            if !blobs.isEmpty {
                plan.notes.append("its \(PanelContentView.formatBytes(blobs.values.reduce(0, +))) of models stay in ~/.ollama")
            }
        case .mlx:
            plan.notes.append("models stay in the HF cache")
        case .splash, .splish:
            plan.notes.append("models stay in the HF cache")
        }
        let store = k == .splash ? AppDelegate.splashModelsDir : (k == .splish ? st.root.map { "\($0)/install/models" } : nil)
        let last = (k == .splash || k == .splish) && replacementCommand(for: k) == nil
        DispatchQueue.global(qos: .userInitiated).async {
            if let store {
                let installs = LibraryScanner.splashInstalls(in: store)
                let prepared = LibraryScanner.preparedGoing(with: store, lastEngine: last)
                plan.storeRemoval = StoreRemoval(installs: installs, entries: prepared)
                plan.installs = installs.count
                plan.preparedBytes = prepared.reduce(0) { $0 + $1.bytes }
            }
            if k == .splash, FileManager.default.fileExists(atPath: EngineScanner.splashDataDir) {
                plan.trash.append(EngineScanner.splashDataDir)
                plan.trashBytes += EngineScanner.diskBytes([EngineScanner.splashDataDir])
            }
            DispatchQueue.main.async { completion(plan) }
        }
    }

    /// Unlink the engine's models, delete prepared weights nothing else uses, move its folders to
    /// the Trash and point its LaunchAgents at the other engine. Model files stay.
    func removeEngine(_ k: EngineKind, confirmed plan: EngineRemovalPlan, completion: @escaping (String?) -> Void) {
        guard let st = model.engines[k], st.managed else { completion("Not installed by a method the panel knows"); return }
        if let b = engineBlocker(k, removing: true) { completion(b); return }
        let agents = engineAgents(k)
        let replacement = replacementCommand(for: k)
        let dataIncluded = k == .splash && FileManager.default.fileExists(atPath: EngineScanner.splashDataDir)
        guard st.root == plan.root, plan.trash == st.trash + (dataIncluded ? [EngineScanner.splashDataDir] : []),
              replacement == plan.replacement, agents.map(\.path) == plan.agentPaths,
              agents.map(\.label) == plan.switched + plan.broken else {
            completion("The installation or its background servers changed. Review the removal again."); return
        }
        guard let job = beginEngineJob(k, action: "Removing", step: "Removing…") else {
            completion("Another operation started. Try again."); return
        }
        let store = k == .splash ? AppDelegate.splashModelsDir : (k == .splish ? st.root.map { "\($0)/install/models" } : nil)
        let last = (k == .splash || k == .splish) && replacement == nil
        let domain = "gui/\(getuid())"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let fm = FileManager.default
            var failure: String?
            func trash(_ path: String) {
                guard failure == nil, fm.fileExists(atPath: path) || (try? fm.destinationOfSymbolicLink(atPath: path)) != nil else { return }
                do { try fm.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil) }
                catch { failure = "Couldn't move \(EngineScanner.tilde(path)) to the Trash: \(error.localizedDescription)" }
            }
            func step(_ s: String) {
                DispatchQueue.main.async {
                    guard let self, self.model.engineJobs[k]?.id == job.id,
                          self.model.engineJobs[k]?.failed == false else { return }
                    self.model.engineJobs[k]?.step = s
                    self.pushUpdate()
                }
            }

            if let store {
                step("Unlinking its models…")
                do {
                    try LibraryScanner.withStoreLocks(AppDelegate.splashModelRoots) {
                        guard let confirmed = plan.storeRemoval else { throw ModelOperationError("Missing model removal plan.") }
                        let installs = LibraryScanner.splashInstalls(in: store)
                        let entries = LibraryScanner.preparedGoing(with: store, lastEngine: last)
                        try confirmed.validate(installs: installs, entries: entries)
                        for install in installs { try LibraryScanner.unlinkSplashInstall(install) }
                        if last {
                            step("Deleting prepared weights…")
                            for entry in entries where fm.fileExists(atPath: entry.dir) { LibraryScanner.removePreparedEntry(entry.dir) }
                        }
                    }
                } catch { failure = error.localizedDescription }
            }
            if failure == nil, k == .ollama {
                step("Quitting Ollama…")
                _ = EngineScanner.run("/usr/bin/osascript", ["-e", "quit app \"Ollama\""])
                for _ in 0..<40 where !EngineScanner.run("/usr/bin/pgrep", ["-x", "Ollama"]).isEmpty { usleep(250_000) }
            }
            if failure == nil {
                step("Moving it to the Trash…")
                if st.method == .homebrew {
                    let formula = k == .splash ? "incoai/tap/splash" : "ollama"
                    if EngineScanner.run("/bin/sh", ["-c", "brew uninstall \(formula)"]).isEmpty,
                       fm.fileExists(atPath: st.root ?? "") {
                        failure = "brew uninstall \(formula) failed"
                    }
                } else {
                    st.trash.forEach(trash)
                }
                if k == .splash { trash(EngineScanner.splashDataDir) }
            }
            if failure == nil {
                for a in agents {
                    var plist = a.plist
                    if let replacement {
                        var args = plist["ProgramArguments"] as? [String] ?? []
                        let program = plist["Program"] as? String ?? args.first ?? ""
                        if (program as NSString).lastPathComponent == "env",
                           let i = args.indices.dropFirst().first(where: { !args[$0].contains("=") }) {
                            args[i] = replacement
                        } else {
                            args = [replacement] + Array(args.dropFirst())
                            if plist["Program"] != nil { plist["Program"] = replacement }
                        }
                        plist["ProgramArguments"] = args
                        var env = plist["EnvironmentVariables"] as? [String: String] ?? [:]
                        // Splish reads the chip through sysctl and system_profiler (/usr/sbin)
                        let path = env["PATH"] ?? "/usr/bin:/bin"
                        if !path.split(separator: ":").contains("/usr/sbin") { env["PATH"] = path + ":/usr/sbin:/sbin" }
                        plist["EnvironmentVariables"] = env
                        do {
                            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                            try data.write(to: URL(fileURLWithPath: a.path), options: .atomic)
                        } catch {
                            failure = "Couldn’t update \(a.label): \(error.localizedDescription)"
                            break
                        }
                    }
                    // launchd keeps the old program until the job is loaded again (the panel's Start loads it)
                    _ = EngineScanner.run("/bin/launchctl", ["bootout", "\(domain)/\(a.label)"])
                    if !EngineScanner.run("/bin/launchctl", ["print", "\(domain)/\(a.label)"]).isEmpty {
                        failure = "Couldn’t unload \(a.label). Check Login Items and try again."
                        break
                    }
                }
            }
            DispatchQueue.main.async {
                guard let self, self.model.engineJobs[k]?.id == job.id else { return }
                self.store.log("engine", ["engine": k.rawValue, "action": "Removing", "ok": failure == nil,
                                          "error": failure ?? NSNull()])
                if failure == nil {
                    self.automaticUpdates.setEnabled(false, for: st)
                    if k == .splish {
                        AppDelegate.splishRoot = nil
                        UserDefaults.standard.removeObject(forKey: "splishDir")
                    }
                    if k == .splash || k == .splish { UserDefaults.standard.removeObject(forKey: "splashEngine") }
                    if k == .mlx, let bin = UserDefaults.standard.string(forKey: "mlxBinDir"),
                       st.root.map({ AppPaths.expand(bin).hasPrefix($0 + "/") }) == true {
                        UserDefaults.standard.removeObject(forKey: "mlxBinDir")
                    }
                }
                self.model.engineJobs[k]?.step = "Refreshing engine details…"
                self.pushUpdate()
                if k == .mlx { self.mlxTypes = self.readMlxTypes(); self.loadMlxCached() }
                self.loadSplashAgents()
                self.refreshAll()
                self.rescanLibrary()
                self.rescanEngines { [weak self] in
                    guard let self, self.model.engineJobs[k]?.id == job.id else { return }
                    if let failure {
                        self.model.engineJobs[k]?.failed = true
                        self.model.engineJobs[k]?.error = failure
                    } else {
                        self.model.engineJobs[k] = nil
                    }
                    self.pushUpdate()
                    completion(failure)
                }
            }
        }
    }
}

// MARK: - Content view

// MARK: - UI helpers

private func uiFont(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
    .systemFont(ofSize: size, weight: weight)
}

private func monoFont(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
    .monospacedDigitSystemFont(ofSize: size, weight: weight)
}

private func uiLabel(_ text: String, _ size: CGFloat, _ weight: NSFont.Weight = .regular,
                     _ color: NSColor = .labelColor, mono: Bool = false) -> NSTextField {
    let l = NSTextField(labelWithString: text)
    l.font = mono ? monoFont(size, weight) : uiFont(size, weight)
    l.textColor = color
    return l
}

private func sysSymbol(_ name: String, fallback: String, size: CGFloat,
                       weight: NSFont.Weight = .regular) -> NSImage? {
    let cfg = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
    let base = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        ?? NSImage(systemSymbolName: fallback, accessibilityDescription: nil)
    return base?.withSymbolConfiguration(cfg)
}

/// Infinite gentle opacity pulse for live indicators.
private func pulse(_ layer: CALayer, to alpha: Float = 0.45, period: CFTimeInterval = 1.4) {
    let a = CABasicAnimation(keyPath: "opacity")
    a.fromValue = 1.0
    a.toValue = alpha
    a.duration = period / 2
    a.autoreverses = true
    a.repeatCount = .infinity
    a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
    layer.add(a, forKey: "pulse")
}

/// Tiny legend glyph: filled dot (pressure) or dashed line (LLM RAM share).
private final class LegendSwatchView: NSView {
    let style: Int // 0 = dot, 1 = dashed line
    var color: NSColor = .systemGreen { didSet { needsDisplay = true } }

    init(style: Int) {
        self.style = style
        super.init(frame: NSRect(x: 0, y: 0, width: 14, height: 10))
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let midY = bounds.midY
        if style == 0 {
            ctx.setFillColor(color.cgColor)
            ctx.fillEllipse(in: CGRect(x: bounds.midX - 3.5, y: midY - 3.5, width: 7, height: 7))
        } else {
            ctx.setStrokeColor(NSColor.controlAccentColor.withAlphaComponent(0.9).cgColor)
            ctx.setLineWidth(1.5)
            ctx.setLineDash(phase: 0, lengths: [3, 2.5])
            ctx.move(to: CGPoint(x: 1, y: midY))
            ctx.addLine(to: CGPoint(x: bounds.width - 1, y: midY))
            ctx.strokePath()
            ctx.setLineDash(phase: 0, lengths: [])
        }
    }
}

// MARK: - Content view

private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

/// Section and hero eyebrows share one style so the hierarchy reads the same everywhere.
private func eyebrow(_ text: String) -> NSTextField {
    let label: String
    switch text {
    case "MLX SERVERS": label = "MLX Servers"
    case "ON HUGGING FACE": label = "Hugging Face"
    default: label = text.capitalized
    }
    return uiLabel(label, 13, .semibold)
}

/// Compact recessed button used for every row action, so right edges and widths line up.
private func rowButton(_ title: String, width: CGFloat = 58) -> ClosureButton {
    let btn = ClosureButton(title: title)
    btn.bezelStyle = .rounded
    btn.controlSize = .small
    btn.font = uiFont(11, .medium)
    btn.translatesAutoresizingMaskIntoConstraints = false
    btn.widthAnchor.constraint(greaterThanOrEqualToConstant: width).isActive = true
    return btn
}

/// Pressure text stays readable in light mode: the hue lives on the symbol and fill only.
private func chipFill(_ color: NSColor) -> CGColor { color.withAlphaComponent(0.20).cgColor }

// MARK: activity captions

/// "97K" / "1.2M"
private func tok(_ n: Int) -> String { AppDelegate.formatCount(n) }
private func pct(_ x: Double) -> String { "\(Int((x * 100).rounded()))%" }

private func etaText(_ seconds: Double) -> String {
    let s = max(0, Int(seconds.rounded()))
    if s < 90 { return "~\(s) s left" }
    if s < 3600 { return "~\(Int((Double(s) / 60).rounded())) min left" }
    return "~\(s / 3600)h \((s % 3600) / 60)m left"
}

private func durText(_ seconds: Double) -> String {
    let s = max(0, Int(seconds.rounded()))
    if s < 60 { return "\(s)s" }
    if s < 3600 { return String(format: "%dm%02ds", s / 60, s % 60) }
    return "\(s / 3600)h\((s % 3600) / 60)m"
}

/// Still describes an in-flight request (a stalled or finished one stops being fresh).
private func freshActivity(_ a: ModelActivity) -> Bool { Date().timeIntervalSince(a.updated) < 45 }

/// Ollama drives the exact figures (the log gives precise progress); else the last request's
/// cache-reuse ratio, so a turn that re-read the whole prompt is obvious.
private func ollamaRowActivity(_ a: ModelActivity?) -> RowActivity? {
    guard let a else { return nil }
    if a.live, freshActivity(a) {
        if a.phase == .prefill {
            var p = ["Reading prompt"]
            if let f = a.fraction { p.append(pct(f)) }
            if let x = a.processed, let t = a.total { p.append("\(tok(x))/\(tok(t))") }
            if let r = a.rate { p.append(String(format: "%.0f t/s", r)) }
            if let e = a.eta { p.append(etaText(e)) }
            return RowActivity(text: p.joined(separator: " · "), fraction: a.fraction, tint: .systemBlue)
        }
        var p = ["Generating"]
        if let r = a.rate { p.append(String(format: "%.0f t/s", r)) }
        if let g = a.processed { p.append("\(tok(g)) tok") }
        return RowActivity(text: p.joined(separator: " · "), fraction: nil, tint: .systemTeal, pulsing: true)
    }
    return lastRequestActivity(a.last, label: "Last")
}

/// MLX logs prompt progress but no generation rate.
private func mlxRowActivity(_ a: ModelActivity?) -> RowActivity? {
    guard let a, freshActivity(a) else { return nil }
    if a.phase == .prefill {
        var p = ["Reading prompt"]
        if let f = a.fraction { p.append(pct(f)) }
        if let x = a.processed, let t = a.total { p.append("\(tok(x))/\(tok(t))") }
        return RowActivity(text: p.joined(separator: " · "), fraction: a.fraction, tint: .systemBlue)
    }
    return RowActivity(text: "Generating", fraction: nil, tint: .systemTeal, pulsing: true)
}

/// Splash exposes rates and activity, but its live prompt percentage only reaches the caller that
/// asked for it, so an in-flight request shows a pulsing meter and average rates.
private func splashRowActivity(_ s: SplashServerState) -> RowActivity? {
    if let a = s.activity, a.live, freshActivity(a) {
        var p = [a.phase == .prefill ? "Reading prompt" : "Generating"]
        if let r = a.phase == .prefill ? s.metrics?.prefillRate : s.metrics?.decodeRate {
            p.append(String(format: "%.0f t/s", r))
        }
        if let t = a.total, t > 0 { p.append("\(tok(t)) in") }
        if let q = s.metrics?.queued, q > 0 { p.append("\(q) queued") }
        return RowActivity(text: p.joined(separator: " · "), fraction: nil,
                           tint: a.phase == .prefill ? .systemBlue : .systemTeal, pulsing: true)
    }
    return lastRequestActivity(s.activity?.last, label: "Last")
}

private func lastRequestActivity(_ last: RequestStats?, label: String) -> RowActivity? {
    guard let l = last else { return nil }
    let cached = l.promptTokens > 0 ? Double(l.cachedTokens) / Double(l.promptTokens) : 0
    var p = [label]
    if l.promptTokens > 0 { p.append("\(tok(l.promptTokens)) in") }
    p.append("\(pct(cached)) cached")
    if let t = l.prefillSeconds { p.append(l.promptTokens > 0 ? "prefill \(durText(t))" : "TTFT \(durText(t))") }
    if let r = l.decodeRate { p.append(String(format: "%.0f t/s", r)) }
    return RowActivity(text: p.joined(separator: " · "), fraction: cached, tint: .systemGreen)
}

private struct RowAction {
    let title: String
    var enabled = true
    let tooltip: String
    let run: () -> Void
}

/// A compact progress line under a model row: a phase-tinted meter plus one monospaced caption.
private struct RowActivity {
    var text: String
    var fraction: Double?             // nil = no usable percentage
    var tint: NSColor
    var pulsing = false               // live but indeterminate: gently animate the meter
}

/// One server a Flush would stop.
struct FlushItem {
    let label: String                 // "Qwen3.8-27B on :8000"
    let stop: () -> Void
}

/// What a Flush would reclaim: `panel` is what this panel started, `external` is anything else
/// (a hand-run `splash serve`, a LaunchAgent, another MLX server) — confirmed separately.
struct FlushPlan {
    var ollamaNames: [String] = []
    var panel: [FlushItem] = []
    var external: [FlushItem] = []
    var panelGB = 0.0
    var externalGB = 0.0
    var isEmpty: Bool { ollamaNames.isEmpty && panel.isEmpty && external.isEmpty }
    var summary: String {
        var parts: [String] = []
        if !ollamaNames.isEmpty { parts.append("unload \(ollamaNames.count) Ollama model\(ollamaNames.count == 1 ? "" : "s")") }
        if !panel.isEmpty { parts.append("stop \(panel.count) panel server\(panel.count == 1 ? "" : "s")") }
        return parts.isEmpty ? "stop the panel's servers" : parts.joined(separator: " and ")
    }
}

private struct ModelTitle {
    let name: String
    let quant: String?

    init(_ full: String) {
        if let colon = full.lastIndex(of: ":"), colon != full.startIndex {
            name = String(full[..<colon])
            quant = String(full[full.index(after: colon)...])
        } else {
            name = full
            quant = nil
        }
    }
}

private struct ModelRow {
    let dot: NSColor
    var hollow = false                // placeholder rows: ring instead of a filled dot
    var pulse = false                 // transitional states only (starting, ejecting)
    let name: String
    var port: Int? = nil              // always shown as a dim suffix when known
    var size = ""
    var detail = ""
    var action: RowAction? = nil
    var info: String? = nil           // hover text: full ids, pid, context, …
    var dimName = false
    var activity: RowActivity? = nil  // live prefill/decode meter, or the last request's summary
}

private struct RowSpec {
    enum Kind {
        case model(ModelRow)
    }
    let key: String
    let kind: Kind

    /// Structural identity. Text-only changes (eject countdown, live sizes) do not
    /// count, so they update labels in place instead of re-animating rows.
    var sig: String {
        switch kind {
        case let .model(r):
            // Presence and kind of the activity line are structural (they change the row height);
            // the meter's value and caption are not, so they update in place.
            let act = r.activity.map { $0.fraction == nil ? "ind" : "det" } ?? "-"
            return "\(key)|\(r.name)|\(r.port ?? 0)|\(r.pulse ? 1 : 0)|\(r.action?.title ?? "-")|\(r.action?.enabled == true ? 1 : 0)|\(act)"
        }
    }
}

/// 34pt row: status dot, name (+ dim port), right-aligned monospaced size · detail, fixed-width action.
/// Rounded 34pt row surface with the shared hover highlight.
private class HoverRowView: NSView {
    private var hoverArea: NSTrackingArea?
    private var heightConstraint: NSLayoutConstraint!
    // Long names slide on hover so the whole name is readable without leaving the row.
    private var nameClip: NSView?
    private var nameLabel: NSTextField?
    private var nameOffset: NSLayoutConstraint?
    private var nameRevealed = false
    private var hovering = false
    var emphasis: NSColor? { didSet { updateSurface() } }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateSurface()
    }

    private func updateSurface() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            let color = emphasis ?? NSColor.labelColor
            let alpha: CGFloat = emphasis == nil ? 0.045 : 0.09
            layer?.backgroundColor = color.withAlphaComponent(alpha + (hovering ? 0.045 : 0)).cgColor
            layer?.borderColor = (emphasis?.withAlphaComponent(0.4) ?? .separatorColor).cgColor
            layer?.borderWidth = contrast ? 1 : (emphasis == nil ? 0 : 0.5)
        }
    }

    private final class NameClipView: NSView {
        weak var row: HoverRowView?

        override func layout() {
            super.layout()
            row?.updateClipMask()
        }
    }

    init(height: CGFloat = 34) {
        super.init(frame: NSRect(x: 0, y: 0, width: 10, height: height))
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        updateSurface()
        translatesAutoresizingMaskIntoConstraints = false
        heightConstraint = heightAnchor.constraint(equalToConstant: height)
        heightConstraint.isActive = true
    }

    /// Rows grow to fit an activity line; structural changes rebuild via `RowSpec.sig`.
    func setRowHeight(_ h: CGFloat) {
        guard abs(heightConstraint.constant - h) > 0.5 else { return }
        heightConstraint.constant = h
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    /// Slide a name that is wider than its clip so it can be read in full, then slide back.
    private func slideName(reveal: Bool) {
        guard let clip = nameClip, let label = nameLabel, let off = nameOffset else { return }
        if reduceMotion { off.constant = 0; nameRevealed = false; updateClipMask(); return }
        let overflow = label.intrinsicContentSize.width - clip.bounds.width
        guard reveal, overflow > 4 else {
            guard off.constant != 0 else { return }
            nameRevealed = false
            updateClipMask()
            NSAnimationContext.runAnimationGroup { $0.duration = 0.22; off.animator().constant = 0 }
            return
        }
        nameRevealed = true
        updateClipMask()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = min(2.5, max(0.6, Double(overflow) / 55))
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            off.animator().constant = -overflow
        }
    }

    /// Fade whichever edge is currently cut off, so a clipped name reads as "there is more".
    private func updateClipMask() {
        guard let clip = nameClip, let layer = clip.layer, let label = nameLabel else { return }
        let w = clip.bounds.width
        let overflow = label.intrinsicContentSize.width - w
        guard overflow > 4, w > 0 else { layer.mask = nil; return }
        let g: CAGradientLayer
        if let m = layer.mask as? CAGradientLayer { g = m } else {
            let m = CAGradientLayer()
            m.startPoint = CGPoint(x: 0, y: 0.5)
            m.endPoint = CGPoint(x: 1, y: 0.5)
            layer.mask = m
            g = m
        }
        g.frame = clip.bounds
        let f = min(0.3, 18 / max(w, 1))
        if nameRevealed {                      // slid: the left edge is cut off
            g.locations = [0, NSNumber(value: f), 1]
            g.colors = [NSColor.clear.cgColor, NSColor.black.cgColor, NSColor.black.cgColor]
        } else {                               // at rest: the right edge is cut off
            g.locations = [0, NSNumber(value: 1 - f), 1]
            g.colors = [NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
        }
    }

    /// Keep the full attributed name inside a flexible clip; neighboring controls stay fixed.
    func makeNameClip(_ label: NSTextField) -> NSView {
        label.lineBreakMode = .byClipping
        label.maximumNumberOfLines = 1
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        let clip = NameClipView()
        clip.row = self
        clip.wantsLayer = true
        clip.layer?.masksToBounds = true
        clip.translatesAutoresizingMaskIntoConstraints = false
        clip.setContentHuggingPriority(.defaultLow, for: .horizontal)
        clip.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        clip.toolTip = label.toolTip
        clip.addSubview(label)
        let offset = label.leadingAnchor.constraint(equalTo: clip.leadingAnchor)
        NSLayoutConstraint.activate([
            offset,
            label.centerYAnchor.constraint(equalTo: clip.centerYAnchor),
            clip.heightAnchor.constraint(equalToConstant: 18),
        ])
        nameClip = clip
        nameLabel = label
        nameOffset = offset
        return clip
    }

    // MARK: hover

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        applyHover(true)
        slideName(reveal: true)
    }
    override func mouseExited(with event: NSEvent) {
        applyHover(false)
        slideName(reveal: false)
    }

    private func applyHover(_ on: Bool) {
        hovering = on
        CATransaction.begin()
        CATransaction.setAnimationDuration(reduceMotion ? 0 : 0.12)
        updateSurface()
        CATransaction.commit()
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

private final class MenuAction: NSObject {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
}

/// A slim rounded meter: a fraction of the track while prefilling, or a gentle pulse when busy
/// without a usable percentage.
private final class ActivityBarView: NSView {
    private let track = CALayer()
    private let fill = CALayer()
    var fraction: Double? { didSet { restyle(animated: true) } }
    var pulsing = false { didSet { restyle(animated: false) } }

    init(tint: NSColor) {
        super.init(frame: NSRect(x: 0, y: 0, width: 96, height: 5))
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        track.backgroundColor = NSColor.textColor.withAlphaComponent(0.12).cgColor
        fill.backgroundColor = tint.cgColor
        layer?.addSublayer(track)
        layer?.addSublayer(fill)
        heightAnchor.constraint(equalToConstant: 4).isActive = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setTint(_ c: NSColor) { fill.backgroundColor = c.cgColor }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        track.frame = bounds
        track.cornerRadius = bounds.height / 2
        fill.cornerRadius = bounds.height / 2
        CATransaction.commit()
        restyle(animated: false)
    }

    private func restyle(animated: Bool) {
        guard bounds.width > 0 else { return }
        CATransaction.begin()
        CATransaction.setAnimationDuration(animated && !reduceMotion ? 0.4 : 0)
        if let f = fraction {
            let w = max(bounds.height, CGFloat(max(0, min(1, f))) * bounds.width)
            fill.frame = CGRect(x: 0, y: 0, width: w, height: bounds.height)
            fill.removeAnimation(forKey: "pulse")
            fill.opacity = 1
        } else {
            fill.frame = bounds
            if pulsing, !reduceMotion {
                pulse(fill, to: 0.35, period: 1.4)
            } else {
                fill.removeAnimation(forKey: "pulse")
                fill.opacity = 0.4
            }
        }
        CATransaction.commit()
    }
}

private final class ModelRowView: HoverRowView {
    private let detailLabel: NSTextField
    private weak var actionButton: ClosureButton?
    private var activityLabel: NSTextField?
    private var activityBar: ActivityBarView?

    init(_ r: ModelRow) {
        detailLabel = NSTextField(labelWithString: ModelRowView.detailText(r))
        super.init(height: r.activity == nil ? 34 : 54)

        let col = NSStackView()
        col.orientation = .vertical
        col.alignment = .leading
        col.spacing = 0
        col.edgeInsets = NSEdgeInsets(top: 4, left: 10, bottom: r.activity == nil ? 4 : 6, right: 10)
        col.translatesAutoresizingMaskIntoConstraints = false
        addSubview(col)
        NSLayoutConstraint.activate([
            col.topAnchor.constraint(equalTo: topAnchor),
            col.centerYAnchor.constraint(equalTo: centerYAnchor),
            col.leadingAnchor.constraint(equalTo: leadingAnchor),
            col.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])

        let row = hstack()
        row.alignment = .centerY
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        col.addArrangedSubview(row)

        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4
        if r.hollow {
            dot.layer?.borderWidth = 1.25
            dot.layer?.borderColor = r.dot.cgColor
        } else {
            dot.layer?.backgroundColor = r.dot.cgColor
            dot.layer?.shadowColor = r.dot.cgColor
            dot.layer?.shadowOpacity = 0.55
            dot.layer?.shadowRadius = 2.5
            dot.layer?.shadowOffset = .zero
        }
        dot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 8),
            dot.heightAnchor.constraint(equalToConstant: 8),
        ])
        if r.pulse, !reduceMotion, let dotLayer = dot.layer {
            pulse(dotLayer, to: 0.4, period: 1.6)
        }

        // The name sits at its full width inside a clipping view, so a long name is revealed by
        // sliding it on hover (see `slideName`) instead of being truncated to "supergem…Q4_K_M".
        let middle = NSMutableParagraphStyle()
        middle.lineBreakMode = .byClipping
        let name = NSAttributedString(string: r.name, attributes: [
            .font: uiFont(13), .paragraphStyle: middle,
            .foregroundColor: r.dimName ? NSColor.secondaryLabelColor : NSColor.labelColor,
        ])
        let nameLabel = NSTextField(labelWithAttributedString: name)
        nameLabel.toolTip = r.info ?? r.name
        let nameClip = makeNameClip(nameLabel)
        toolTip = r.info

        detailLabel.font = monoFont(10.5)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.alignment = .right
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.maximumNumberOfLines = 1
        detailLabel.setContentHuggingPriority(.required, for: .horizontal)
        detailLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        row.addView(dot, in: .leading)
        row.addView(nameClip, in: .leading)
        if let port = r.port {
            // own label so a long name never eats the port
            let portLabel = uiLabel(":\(port)", 11, .regular, .secondaryLabelColor, mono: true)
            portLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
            portLabel.setContentHuggingPriority(.required, for: .horizontal)
            row.addView(portLabel, in: .leading)
            row.setCustomSpacing(4, after: nameClip)
        }
        row.addView(detailLabel, in: .trailing)

        if let a = r.action {
            let btn = rowButton(a.title)
            btn.isEnabled = a.enabled
            btn.toolTip = a.tooltip
            btn.onAction = a.run
            btn.setAccessibilityLabel("\(a.title) \(r.name)")
            actionButton = btn
            row.addView(btn, in: .trailing)
        }

        if let a = r.activity {
            let actStack = NSStackView()
            actStack.orientation = .vertical
            actStack.alignment = .leading
            actStack.spacing = 3
            actStack.translatesAutoresizingMaskIntoConstraints = false
            let label = uiLabel(a.text, 10, .regular, .secondaryLabelColor, mono: true)
            label.alignment = .left
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let bar = ActivityBarView(tint: a.tint)
            bar.fraction = a.fraction
            bar.pulsing = a.pulsing
            actStack.addArrangedSubview(label)
            actStack.addArrangedSubview(bar)
            label.widthAnchor.constraint(equalTo: actStack.widthAnchor).isActive = true
            bar.widthAnchor.constraint(equalTo: actStack.widthAnchor).isActive = true
            col.addArrangedSubview(actStack)
            actStack.widthAnchor.constraint(equalTo: col.widthAnchor, constant: -20).isActive = true
            col.setCustomSpacing(3, after: row)
            activityLabel = label
            activityBar = bar
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    static func detailText(_ r: ModelRow) -> String {
        [r.size, r.detail].filter { !$0.isEmpty }.joined(separator: " · ")
    }


    func update(_ r: ModelRow) {
        detailLabel.stringValue = ModelRowView.detailText(r)
        toolTip = r.info
        actionButton?.onAction = r.action?.run
        actionButton?.isEnabled = r.action?.enabled ?? false
        actionButton?.toolTip = r.action?.tooltip
        if let a = r.activity {
            activityLabel?.stringValue = a.text
            activityBar?.setTint(a.tint)
            activityBar?.pulsing = a.pulsing
            activityBar?.fraction = a.fraction
            setRowHeight(54)
        } else {
            setRowHeight(34)
        }
    }

}

final class PanelContentView: NSView, NSSearchFieldDelegate, NSMenuDelegate {
    static let preferredWidth: CGFloat = 416
    private let workspace: Bool
    private var managerNote: NSTextField?
    private let model: PanelModel
    private weak var appDelegate: AppDelegate?

    private var graphView: PressureGraphView!
    private var memoryValues: [NSTextField] = []
    private var heroValueLabel: NSTextField!
    private var heroTotalLabel: NSTextField!
    private var pressureChip: NSStackView!
    private var pressureChipLabel: NSTextField!
    private var pressureChipSymbol: NSImageView!
    private var swapChip: NSStackView!
    private var swapChipLabel: NSTextField!
    private var flushButton: ClosureButton!
    private var flushSection: NSStackView!
    private var flushRows: NSStackView!
    private var flushConfirming = false
    private var flushSig = ""
    private var activeRows: NSStackView!
    private var activeMeta: NSTextField!
    private var runtimeSummary: NSTextField!
    private var apiLabel: NSTextField!
    private var apiButton: ClosureButton!
    private var apiCopy: ClosureButton!
    private var apiCancel: ClosureButton!
    private var rootStack: NSStackView!
    /// Popover height that fits the current rows (16 top + 12 bottom around the root stack).
    private(set) var fittedHeight: CGFloat = 600

    // Hugging Face
    private var hfQuantRow: NSView!
    private var hfQuantPopup: NSPopUpButton!
    private var hfCard: NSView!
    private var hfCardStatusRow: NSView!
    private var hfCardStatus: NSTextField!
    private var hfInfoLabel: NSTextField!
    private var hfActionRow: NSView!
    private var hfOllamaButton: ClosureButton!
    private var hfSplashButton: ClosureButton!
    private var hfMlxButton: ClosureButton!
    private var hfJobRow: NSView!
    private var hfProgress: NSProgressIndicator!
    private var hfJobLabel: NSTextField!
    private var hfJobButton: ClosureButton!
    private var hfExpanded: String?                 // the Hugging Face result shown as a card
    private var hfDebounce: Timer?
    private var hfSearchedRecent: Bool?
    private var hfExpandFirst = false               // debug `--hf-search`: open the first result

    /// Debug screenshots (`--hf-search`): the Library tab with the query typed and its first result open.
    func showSearchQuery(_ query: String) {
        tab = .library
        applyTab()
        libSearch.stringValue = query
        hfSearchedRecent = true
        hfExpandFirst = true
        rebuild()
    }
    private var hfDetailSig = ""

    private var searchOnline: NSButton!
    private var errorStrip: NSStackView!
    private var errorMessage: NSTextField!
    private var graphCard: NSView!
    private var pages: [Tab: (scroll: NSScrollView, height: NSLayoutConstraint)] = [:]
    private var rowCache: [String: NSView] = [:]
    private var lastRowSig = ""

    // One set of operational views. The popover shows Running only.
    enum Tab: Int, CaseIterable { case running, library, engines }
    private var tabStacks: [NSStackView] = []
    private(set) var tab: Tab = .running

    // Recent strip (Running tab)
    private var recentSection: NSStackView!
    private var recentRows: NSStackView!

    // Library tab
    private struct PendingDelete {
        let token = UUID()
        let key: String
        let ids: [String]
        var busy = false
        var error: String?
    }
    private var libDiskLabel: NSTextField!
    private var libDupLabel: NSTextField!
    private var libSearch: NSSearchField!
    private var libFilter: NSSegmentedControl!
    private var libScroll: NSScrollView!
    private var libScrollHeight: NSLayoutConstraint!
    private var libList: NSStackView!
    private var libSig = ""
    private var pendingDelete: PendingDelete?

    // Engines tab
    private struct PendingEngineRemoval {
        let id = UUID()
        let kind: EngineKind
        var plan: EngineRemovalPlan?
        var busy = false
        var error: String?
    }
    private var engMetaLabel: NSTextField!
    private var engCheckButton: ClosureButton!
    private var automaticUpdateButton: ClosureButton!
    private var engList: NSStackView!
    private var engChoiceRow: NSView!
    private var engChoice: NSSegmentedControl!
    private var engSig = ""
    private var engineFilter: NSSegmentedControl!
    private var engineNote: NSTextField!
    private var pendingEngineRemoval: PendingEngineRemoval?

    init(model: PanelModel, appDelegate: AppDelegate, workspace: Bool = false) {
        self.workspace = workspace
        self.model = model
        self.appDelegate = appDelegate
        super.init(frame: NSRect(x: 0, y: 0, width: workspace ? 720 : Self.preferredWidth, height: 600))
        buildUI()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(displaySettingsChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        applyTab()
        rebuild()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit { NSWorkspace.shared.notificationCenter.removeObserver(self) }

    func refreshVisibleTab() {
        guard let window, window.isVisible, window.occlusionState.contains(.visible) else { return }
        if tab == .library, let snap = model.library, Date().timeIntervalSince(snap.scannedAt) > 60 {
            appDelegate?.rescanLibrary()
        }
        if tab == .engines { refreshEnginesIfStale() }
        rebuild()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        displaySettingsChanged()
    }

    @objc private func displaySettingsChanged() {
        guard graphCard != nil, apiCancel != nil, !workspace || engList != nil else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            graphCard.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.045).cgColor
            graphCard.layer?.borderColor = NSColor.separatorColor.cgColor
            hfCard?.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.045).cgColor
            lastRowSig = ""; libSig = ""; engSig = ""
            graphView.updateAnimation()
            rebuild()
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if !workspace, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           let key = event.charactersIgnoringModifiers {
            if key == "r" { refreshNow(); return true }
            if key == "l" { showLoadSheet(); return true }
            if key == "1" { return true }
            if let page = ManagementPage.shortcut(key) {
                appDelegate?.showManager(page, search: key == "f")
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    func cancelCurrentAction() -> Bool {
        if tab == .library, let pending = pendingDelete, !pending.busy {
            pendingDelete = nil
        } else if tab == .engines, let pending = pendingEngineRemoval, !pending.busy {
            pendingEngineRemoval = nil
        } else if tab == .running, flushConfirming {
            flushConfirming = false
        } else if tab == .library, hfExpanded != nil {
            hfExpanded = nil
        } else if tab == .library, !libSearch.stringValue.isEmpty {
            libSearch.stringValue = ""
            searchHFFromLibrary(now: false)
        } else { return false }
        rebuild()
        return true
    }

    // MARK: build

    private func hairline() -> NSView {
        let v = NSBox()
        v.boxType = .separator
        v.translatesAutoresizingMaskIntoConstraints = false
        v.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return v
    }

    private func makeSectionHeader(_ title: String, accessory: NSView? = nil) -> (NSStackView, NSTextField) {
        let h = hstack()
        h.alignment = .centerY
        h.spacing = 8
        let heading = eyebrow(title)
        if workspace { heading.font = uiFont(15, .semibold) }
        h.addArrangedSubview(heading)
        let meta = uiLabel("", 10.5, .regular, .secondaryLabelColor, mono: true)
        h.addView(meta, in: .trailing)
        if let accessory { h.addView(accessory, in: .trailing) }
        return (h, meta)
    }

    func showLoadSheet() {
        guard let app = appDelegate else { return }
        if !workspace {
            app.showManager(.running)
            app.management?.panel.showLoadSheet()
            return
        }
        guard let window, window.attachedSheet == nil else { return }
        ModelLoadSheet { [weak self] in self?.directChoices() ?? [] }.present(app: app, in: window)
    }

    private func directChoices() -> [ModelLoadChoice] {
        guard let app = appDelegate else { return [] }
        let live = app.liveKeys()
        var choices: [ModelLoadChoice] = []
        for entry in model.library?.models ?? [] where !live.contains(entry.key) {
            for copy in entry.instances {
                choices += app.additionalLoadChoices(copy, name: entry.name)
            }
            for copy in entry.instances where canLoad(copy) {
                let engine = copy.backend == .hf ? app.splashEngine(forModel: copy.ref) : copy.place
                let name = entry.name + (copy.backend == .ollama && copy.ref != entry.name ? " · \(copy.ref)" : "")
                let source = copy.backend == .mlx ? (copy.repo ?? entry.name) : copy.ref
                let detail = copy.backend == .hf ? "\(engine) may download additional files.\n\(source)" : "\(engine) · \(Self.formatBytes(copy.weightsBytes))\n\(source)"
                choices.append(.init(key: "library:\(copy.id)", name: name, engine: engine,
                                     detail: detail) { [weak app] in
                    app?.loadInstance(copy)
                })
            }
        }
        if model.ollamaUp && model.startBlocker(.ollama) == nil {
            let known = Set(choices.filter { $0.engine == "Ollama" }.map(\.key))
            for name in model.installed where !model.loaded.contains(where: { $0.name == name }) && !model.pendingLoads.contains(name) {
                let key = "library:ollama|\(name)"
                if !known.contains(key) {
                    choices.append(.init(key: key, name: name, engine: "Ollama", detail: "Load in Ollama for 30 minutes.") { [weak app] in app?.loadModel(name) })
                }
            }
        }
        if model.startBlocker(.mlx) == nil {
            for server in model.mlxServers where server.configured && !server.running &&
                !model.mlxServers.contains(where: { $0.running && $0.port == server.port }) && app.portBlocker(server.port, for: .mlx) == nil {
                choices.append(.init(key: "saved-mlx:\(server.port):\(server.binary):\(server.args)", name: "Start \(server.name) · :\(server.port)",
                                     engine: "MLX", detail: "Start the saved MLX server with its original settings.") { [weak app] in app?.startMlx(server) })
            }
        }
        if model.startBlocker(.splash) == nil {
            for server in model.splashServers where server.configured && !server.running {
                let other = model.splashServers.first { $0.running && $0.port == server.port }
                let name = server.agentModel ?? server.id
                choices.append(.init(key: "saved:\(server.id):\(name):\(server.port):\(other?.pid ?? 0)", name: "\(other == nil ? "Start" : "Switch to") \(name) · :\(server.port)",
                                     engine: server.engine, detail: other.map { "Replaces \($0.shortName) on port \(server.port)." } ?? "Start the saved server with its original settings.") { [weak app] in app?.startSplash(server) })
            }
        }
        choices += app.profileLoadChoices()
        return choices.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func makeLegendChip(swatch: LegendSwatchView, text: String) -> NSView {
        let chip = hstack()
        chip.alignment = .centerY
        chip.spacing = 5
        chip.edgeInsets = NSEdgeInsets(top: 0, left: 2, bottom: 0, right: 2)
        chip.addArrangedSubview(swatch)
        chip.addArrangedSubview(uiLabel(text, 10.5, .medium, .secondaryLabelColor))
        chip.setHuggingPriority(.required, for: .horizontal)
        return chip
    }

    /// Adds `view` full-width to the root stack with `after` points below it.
    private func addFull(_ view: NSView, to root: NSStackView, after spacing: CGFloat) {
        root.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        root.setCustomSpacing(spacing, after: view)
    }

    private func makeRowStack() -> NSStackView {
        let s = NSStackView()
        s.orientation = .vertical
        s.alignment = .width
        s.spacing = 0
        s.detachesHiddenViews = true
        return s
    }

    private func buildUI() {
        let surface: NSView
        let inset: CGFloat = workspace ? 24 : 16
        if workspace {
            surface = self
        } else {
            let glass = NSGlassEffectView()
            glass.cornerRadius = 24
            glass.translatesAutoresizingMaskIntoConstraints = false
            addSubview(glass)
            NSLayoutConstraint.activate([glass.topAnchor.constraint(equalTo: topAnchor), glass.bottomAnchor.constraint(equalTo: bottomAnchor),
                                         glass.leadingAnchor.constraint(equalTo: leadingAnchor), glass.trailingAnchor.constraint(equalTo: trailingAnchor)])
            surface = glass
        }

        let root = NSStackView()
        rootStack = root
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 8
        root.detachesHiddenViews = true
        root.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(root)

        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: surface.topAnchor, constant: workspace ? 18 : 16),
            root.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: inset),
            root.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -inset)
        ])

        if workspace {
            root.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16).isActive = true
        } else {
            let header = hstack()
            header.spacing = 8
            header.alignment = .centerY
            let icon = NSImageView(image: sysSymbol("memorychip", fallback: "cpu", size: 15, weight: .medium) ?? NSImage())
            icon.contentTintColor = .controlAccentColor
            header.addArrangedSubview(icon)
            header.addArrangedSubview(uiLabel("Local AI Manager", 14, .semibold))
            let refresh = ClosureButton(title: "")
            refresh.isBordered = false
            refresh.setAccessibilityLabel("Refresh")
            refresh.image = sysSymbol("arrow.clockwise", fallback: "arrow.clockwise.circle", size: 13, weight: .medium)
            refresh.imagePosition = .imageOnly
            refresh.toolTip = "Refresh now (⌘R)"
            refresh.onAction = { [weak self] in self?.refreshNow() }
            header.addView(refresh, in: .trailing)
            header.addView(makeMoreMenu(), in: .trailing)
            addFull(header, to: root, after: 14)
        }
        errorStrip = hstack()
        errorStrip.alignment = .centerY
        errorStrip.spacing = 8
        errorStrip.isHidden = true
        let warning = NSImageView(image: sysSymbol("exclamationmark.triangle.fill", fallback: "exclamationmark.circle", size: 13) ?? NSImage())
        warning.contentTintColor = .systemOrange
        errorMessage = NSTextField(wrappingLabelWithString: "")
        errorMessage.font = uiFont(12)
        errorMessage.preferredMaxLayoutWidth = Self.preferredWidth - 140
        errorMessage.maximumNumberOfLines = 3
        errorMessage.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let dismiss = rowButton("Dismiss")
        dismiss.onAction = { [weak self] in self?.model.operationError = nil; self?.rebuild() }
        errorStrip.addView(warning, in: .leading)
        errorStrip.addView(errorMessage, in: .leading)
        errorStrip.addView(dismiss, in: .trailing)
        addFull(errorStrip, to: root, after: 12)
        let sections: [Tab] = workspace || CommandLine.arguments.contains("--hf-search") ? Tab.allCases : [.running]
        for page in sections {
            let t = NSStackView()
            t.orientation = .vertical
            t.alignment = .leading
            t.spacing = 8
            t.detachesHiddenViews = true
            tabStacks.append(t)
            if page == .library {
                addFull(t, to: root, after: 0)
            } else {
                let scroll = NSScrollView()
                scroll.drawsBackground = false
                scroll.borderType = .noBorder
                scroll.hasVerticalScroller = false
                let doc = FlippedView()
                doc.translatesAutoresizingMaskIntoConstraints = false
                scroll.documentView = doc
                t.translatesAutoresizingMaskIntoConstraints = false
                doc.addSubview(t)
                let height = scroll.heightAnchor.constraint(equalToConstant: 320)
                NSLayoutConstraint.activate([
                    t.topAnchor.constraint(equalTo: doc.topAnchor), t.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
                    t.leadingAnchor.constraint(equalTo: doc.leadingAnchor), t.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
                    doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
                    doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
                    doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
                ])
                height.isActive = !workspace
                scroll.setContentHuggingPriority(.defaultLow, for: .vertical)
                pages[page] = (scroll, height)
                addFull(scroll, to: root, after: workspace ? 0 : 8)
            }
        }
        let run = tabStacks[0]

        // hero — total LLM RAM of physical, pressure chip (+ swap warning when heavy)
        let hero = hstack()
        hero.alignment = .top
        let heroLeft = NSStackView()
        heroLeft.orientation = .vertical
        heroLeft.alignment = .leading
        heroLeft.spacing = 1
        let memoryTitle = uiLabel("Model Memory", workspace ? 15 : 12, .semibold, workspace ? .labelColor : .secondaryLabelColor)
        memoryTitle.toolTip = "Estimated memory used by local models. MLX uses weight size when available."
        heroLeft.addArrangedSubview(memoryTitle)
        let figureRow = hstack()
        figureRow.alignment = .firstBaseline
        figureRow.spacing = 4
        heroValueLabel = uiLabel("0.0", workspace ? 34 : 26, .semibold, mono: true)
        heroTotalLabel = uiLabel(String(format: "GB of %.0f GB", model.totalGB), 12, .medium, .secondaryLabelColor)
        figureRow.addArrangedSubview(heroValueLabel)
        figureRow.addArrangedSubview(heroTotalLabel)
        heroLeft.addArrangedSubview(figureRow)

        let heroRight = NSStackView()
        heroRight.orientation = .vertical
        heroRight.alignment = .trailing
        heroRight.spacing = 6
        heroRight.detachesHiddenViews = true

        pressureChip = hstack()
        pressureChip.alignment = .centerY
        pressureChip.spacing = 5
        pressureChip.edgeInsets = NSEdgeInsets(top: 4, left: 9, bottom: 4, right: 9)
        pressureChip.wantsLayer = true
        pressureChip.layer?.cornerRadius = 11
        pressureChip.toolTip = "macOS memory pressure"
        pressureChipSymbol = NSImageView(image: NSImage())
        pressureChipLabel = uiLabel("Normal", 11, .semibold, .labelColor)
        pressureChip.addArrangedSubview(pressureChipSymbol)
        pressureChip.addArrangedSubview(pressureChipLabel)
        pressureChip.setHuggingPriority(.required, for: .horizontal)
        heroRight.addArrangedSubview(pressureChip)

        swapChip = hstack()
        swapChip.alignment = .centerY
        swapChip.spacing = 5
        swapChip.edgeInsets = NSEdgeInsets(top: 4, left: 9, bottom: 4, right: 9)
        swapChip.wantsLayer = true
        swapChip.layer?.cornerRadius = 11
        swapChip.toolTip = "Swap usage above 16 GB — the system is under heavy memory pressure"
        let swapSymbol = NSImageView(image: sysSymbol("externaldrive.badge.exclamationmark",
                                                      fallback: "externaldrive", size: 10, weight: .medium) ?? NSImage())
        swapSymbol.contentTintColor = .systemOrange
        swapChipLabel = uiLabel("", 11, .semibold, .labelColor)
        swapChip.addArrangedSubview(swapSymbol)
        swapChip.addArrangedSubview(swapChipLabel)
        swapChip.isHidden = true
        swapChip.setHuggingPriority(.required, for: .horizontal)
        heroRight.addArrangedSubview(swapChip)

        flushButton = ClosureButton(title: "Free Memory")
        flushButton.bezelStyle = .rounded
        flushButton.controlSize = .small
        flushButton.setAccessibilityLabel("Free model memory")
        flushButton.toolTip = "Free model memory — unload Ollama models and stop the servers this panel started"
        flushButton.onAction = { [weak self] in self?.beginFlush() }
        flushButton.isHidden = true
        heroRight.addArrangedSubview(flushButton)

        hero.addView(heroLeft, in: .leading)
        hero.addView(heroRight, in: .trailing)
        addFull(hero, to: run, after: 10)

        // graph card (rounded 12, recessed surface + hairline border)
        let card = NSView()
        graphCard = card
        card.wantsLayer = true
        card.layer?.backgroundColor = NSColor.textColor.withAlphaComponent(0.045).cgColor
        card.layer?.cornerRadius = 12
        card.layer?.borderWidth = 0.5
        card.layer?.borderColor = NSColor.textColor.withAlphaComponent(0.09).cgColor
        card.toolTip = "Last 5 minutes · Solid: RAM used · Dashed: model memory estimate"
        graphView = PressureGraphView()
        graphView.model = model
        graphView.setAccessibilityElement(true)
        graphView.setAccessibilityRole(.image)
        graphView.setAccessibilityLabel("Memory use over the last five minutes")
        graphView.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(graphView)
        NSLayoutConstraint.activate([
            graphView.topAnchor.constraint(equalTo: card.topAnchor, constant: 6),
            graphView.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -6),
            graphView.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            graphView.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            graphView.heightAnchor.constraint(equalToConstant: workspace ? 102 : 68),
        ])
        addFull(card, to: run, after: 6)

        // legend chips + stats caption
        let usedSwatch = LegendSwatchView(style: 0)
        usedSwatch.color = PressureGraphView.usedColor
        let llmSwatch = LegendSwatchView(style: 1)
        for s in [usedSwatch, llmSwatch] {
            s.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                s.widthAnchor.constraint(equalToConstant: 14),
                s.heightAnchor.constraint(equalToConstant: 10),
            ])
        }
        let legend = hstack()
        legend.spacing = 8
        legend.addArrangedSubview(makeLegendChip(swatch: usedSwatch, text: "RAM used"))
        legend.addArrangedSubview(makeLegendChip(swatch: llmSwatch, text: "Model memory"))
        legend.addView(uiLabel("Last 5 minutes", 11, .regular, .secondaryLabelColor), in: .trailing)
        addFull(legend, to: run, after: 6)

        let metrics = hstack()
        metrics.alignment = .top
        metrics.distribution = .fillEqually
        metrics.spacing = 8
        for label in workspace ? ["In Use", "Wired", "Compressed", "Free", "Swap"] : ["In Use", "Free", "Swap"] {
            let value = uiLabel("", workspace ? 15 : 13, .medium, mono: true)
            value.setAccessibilityLabel(label)
            memoryValues.append(value)
            let column = NSStackView(views: [uiLabel(label, 11, .regular, .secondaryLabelColor), value])
            column.orientation = .vertical
            column.alignment = .leading
            column.spacing = 2
            metrics.addArrangedSubview(column)
        }
        addFull(metrics, to: run, after: workspace ? 18 : 12)

        // flush — inline confirmation, shown only when a flush would stop a server the panel
        // didn't start (see `makeFlushConfirmRow`)
        flushSection = NSStackView()
        flushSection.orientation = .vertical
        flushSection.alignment = .leading
        flushSection.spacing = 6
        flushSection.isHidden = true
        flushRows = makeRowStack()
        addFull(flushSection, to: run, after: 10)
        addFull(flushRows, to: flushSection, after: 0)

        let load = rowButton("Load Model…", width: 100)
        load.image = sysSymbol("plus", fallback: "plus.circle", size: 11, weight: .medium)
        load.imagePosition = .imageLeading
        load.onAction = { [weak self] in self?.showLoadSheet() }
        load.toolTip = "Choose a workload, local model or server (⌘L)"
        let actions = hstack()
        actions.alignment = .centerY
        actions.spacing = 8
        if workspace {
            let agent = rowButton("Coding Agent…", width: 108)
            agent.toolTip = "Open OMP or Pi with a local model and project folder"
            agent.onAction = { [weak self] in self?.appDelegate?.showCodingAgent() }
            actions.addArrangedSubview(agent)
            let tune = rowButton("Enhancements…", width: 115)
            tune.toolTip = "Choose a checkpoint, tune inference or compare configurations"
            tune.onAction = { [weak self] in self?.appDelegate?.showEnhancements() }
            actions.addArrangedSubview(tune)
        }
        actions.addArrangedSubview(load)
        let (active, meta) = makeSectionHeader("Active Models", accessory: actions)
        activeMeta = meta
        activeRows = makeRowStack()
        addFull(hairline(), to: run, after: 10)
        addFull(active, to: run, after: 6)
        addFull(activeRows, to: run, after: 10)

        // recent — favorites and last used, one click to load again
        recentSection = NSStackView()
        recentSection.orientation = .vertical
        recentSection.alignment = .leading
        recentSection.spacing = 6
        let (recentHeader, _) = makeSectionHeader("QUICK LOAD")
        addFull(recentSection, to: run, after: 10)
        addFull(hairline(), to: recentSection, after: 10)
        addFull(recentHeader, to: recentSection, after: 6)
        recentRows = makeRowStack()
        addFull(recentRows, to: recentSection, after: 0)

        addFull(hairline(), to: run, after: 10)
        let engines = hstack()
        engines.alignment = .centerY
        runtimeSummary = uiLabel("", 12, .medium, .secondaryLabelColor)
        runtimeSummary.lineBreakMode = .byTruncatingTail
        runtimeSummary.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let manage = rowButton("Engines…")
        manage.onAction = { [weak self] in self?.appDelegate?.showManager(.engines) }
        engines.addView(runtimeSummary, in: .leading)
        engines.addView(manage, in: .trailing)
        addFull(engines, to: run, after: 10)
        let api = hstack()
        api.spacing = 6
        api.alignment = .centerY
        apiLabel = uiLabel("Local API", 12, .medium)
        apiLabel.lineBreakMode = .byTruncatingTail
        apiLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        api.addView(apiLabel, in: .leading)
        apiCopy = rowButton("Copy URL")
        apiCopy.onAction = { [weak self] in
            guard let controller = self?.appDelegate?.localAPI, controller.phase == .listening else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString("http://127.0.0.1:\(controller.port)/v1", forType: .string)
        }
        api.addView(apiCopy, in: .trailing)
        apiButton = rowButton("Start…")
        apiButton.onAction = { [weak self] in
            guard let self, let app = self.appDelegate else { return }
            if !self.workspace { app.showManager(.running) }
            if let window = app.management?.window, window.attachedSheet == nil { app.toggleLocalAPI(in: window) }
        }
        api.addView(apiButton, in: .trailing)
        apiCancel = rowButton("Cancel")
        apiCancel.onAction = { [weak self] in self?.appDelegate?.localAPI.cancelRequest() }
        api.addView(apiCancel, in: .trailing)
        addFull(api, to: run, after: 0)

        if sections.contains(.library) {
            buildHFViews()
            buildLibrary(in: tabStacks[Tab.library.rawValue])
            buildEngines(in: tabStacks[Tab.engines.rawValue])
        }
        if !workspace {
            addFull(hairline(), to: root, after: 8)
            let footer = hstack()
            footer.alignment = .centerY
            let note = uiLabel("", 11, .regular, .secondaryLabelColor)
            note.lineBreakMode = .byTruncatingTail
            note.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let open = ClosureButton(title: "Open Manager")
            open.image = sysSymbol("sidebar.left", fallback: "macwindow", size: 12)
            open.imagePosition = .imageLeading
            open.bezelStyle = .rounded
            open.toolTip = "Open the model library, engines and performance tools"
            open.onAction = { [weak self] in self?.appDelegate?.showManager() }
            managerNote = note
            footer.addView(note, in: .leading)
            footer.addView(open, in: .trailing)
            addFull(footer, to: root, after: 0)
        }
    }

    private func makeMoreMenu() -> NSView {
        let more = NSPopUpButton(frame: .zero, pullsDown: true)
        more.bezelStyle = .recessed
        more.controlSize = .small
        more.isBordered = false
        (more.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
        let title = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        title.image = sysSymbol("ellipsis.circle", fallback: "ellipsis", size: 12)
        more.menu?.addItem(title)
        for (page, key) in [(ManagementPage.library, "2"), (.engines, "3"), (.recommendations, "4"), (.benchmarks, "5"), (.settings, ",")] {
            let item = menuItem(page.rawValue + "…") { [weak self] in self?.appDelegate?.showManager(page) }
            item.keyEquivalent = key
            item.image = NSImage(systemSymbolName: page.symbol, accessibilityDescription: nil)
            more.menu?.addItem(item)
        }
        more.menu?.addItem(.separator())
        let items: [(String, Selector, String)] = [
            ("Refresh", #selector(menuRefresh), "r"),
            ("Open Activity Monitor", #selector(menuActivityMonitor), ""),
        ]
        for (t, sel, key) in items {
            let item = NSMenuItem(title: t, action: sel, keyEquivalent: key)
            item.target = self
            more.menu?.addItem(item)
        }
        let servers = NSMenuItem(title: "Servers", action: nil, keyEquivalent: "")
        servers.submenu = NSMenu()
        more.menu?.addItem(servers)
        let login = NSMenuItem(title: "Open at Login", action: #selector(menuLogin(_:)), keyEquivalent: "")
        login.target = self
        more.menu?.addItem(login)
        more.menu?.delegate = self
        more.menu?.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Local AI Manager", action: #selector(menuQuit), keyEquivalent: "q")
        quit.target = self
        more.menu?.addItem(quit)
        more.toolTip = "More Options"
        more.setAccessibilityLabel("More Options")
        return more
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let login = menu.items.first(where: { $0.action == #selector(menuLogin(_:)) }) else { return }
        if let servers = menu.item(withTitle: "Servers"), let appDelegate {
            servers.submenu = appDelegate.runtimeMenu()
        }
        login.isHidden = AppPaths.hasAppLoginAgent
        login.state = !login.isHidden && SMAppService.mainApp.status == .enabled ? .on : .off
    }

    @objc private func menuLogin(_ item: NSMenuItem) {
        let status = SMAppService.mainApp.status
        appDelegate?.changeLogin(status != .enabled && status != .requiresApproval, in: nil)
        if let menu = item.menu { menuNeedsUpdate(menu) }
    }

    @objc private func menuRefresh() { refreshNow() }
    @objc private func menuQuit() { NSApp.terminate(nil) }
    @objc private func menuActivityMonitor() {
        NSWorkspace.shared.openApplication(
            at: URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"),
            configuration: NSWorkspace.OpenConfiguration())
    }

    func refreshNow() {
        appDelegate?.refreshAll()
        if tab == .library { appDelegate?.rescanLibrary() }
        if tab == .engines { appDelegate?.rescanEngines() }
        rebuild()
    }

    // MARK: Hugging Face section

    private func formLabel(_ text: String) -> NSTextField {
        let l = uiLabel(text, 11, .medium, .secondaryLabelColor)
        l.translatesAutoresizingMaskIntoConstraints = false
        l.widthAnchor.constraint(equalToConstant: 40).isActive = true
        return l
    }

    private func formRow(_ label: String, _ control: NSView) -> NSView {
        let row = hstack()
        row.alignment = .centerY
        row.spacing = 6
        row.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        row.distribution = .fill
        row.addArrangedSubview(formLabel(label))
        row.addArrangedSubview(control)
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        control.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return row
    }

    /// The expanded result's card (quant, fit, targets) and the job row. Built once and moved into
    /// the Library list, so the quant selection survives list rebuilds.
    private func buildHFViews() {
        hfQuantPopup = NSPopUpButton()
        hfQuantPopup.setAccessibilityLabel("Quantization")
        hfQuantPopup.controlSize = .small
        hfQuantPopup.font = monoFont(11)
        hfQuantPopup.target = self
        hfQuantPopup.action = #selector(hfQuantPicked)
        hfQuantRow = formRow("Quant", hfQuantPopup)

        hfCardStatus = uiLabel("", 10.5, .regular, .secondaryLabelColor)
        hfCardStatus.lineBreakMode = .byTruncatingTail
        hfCardStatus.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let statusRow = hstack()
        statusRow.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        statusRow.addView(hfCardStatus, in: .leading)
        hfCardStatusRow = statusRow

        // info + targets
        hfInfoLabel = uiLabel("", 10.5, .regular, .secondaryLabelColor, mono: true)
        hfInfoLabel.lineBreakMode = .byTruncatingTail
        hfInfoLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        hfOllamaButton = rowButton("Ollama", width: 72)
        hfOllamaButton.image = sysSymbol("arrow.down.circle", fallback: "arrow.down", size: 10)
        hfOllamaButton.imagePosition = .imageLeading
        hfOllamaButton.onAction = { [weak self] in self?.hfSend(to: .ollama) }
        hfSplashButton = rowButton("Splash", width: 72)
        hfSplashButton.image = sysSymbol("play.circle", fallback: "play", size: 10)
        hfSplashButton.imagePosition = .imageLeading
        hfSplashButton.onAction = { [weak self] in self?.hfSend(to: .splash) }
        hfMlxButton = rowButton("MLX", width: 72)
        hfMlxButton.image = sysSymbol("arrow.down.circle", fallback: "arrow.down", size: 10)
        hfMlxButton.imagePosition = .imageLeading
        hfMlxButton.onAction = { [weak self] in self?.hfSend(to: .mlx) }
        let actionRow = hstack()
        actionRow.alignment = .centerY
        actionRow.spacing = 6
        actionRow.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        actionRow.addView(hfInfoLabel, in: .leading)
        actionRow.addView(hfOllamaButton, in: .trailing)
        actionRow.addView(hfSplashButton, in: .trailing)
        actionRow.addView(hfMlxButton, in: .trailing)
        hfActionRow = actionRow

        let card = NSStackView(views: [hfQuantRow, hfCardStatusRow, hfActionRow])
        card.orientation = .vertical
        card.alignment = .width
        card.spacing = 6
        card.detachesHiddenViews = true
        card.edgeInsets = NSEdgeInsets(top: 8, left: 0, bottom: 8, right: 0)
        card.wantsLayer = true
        card.layer?.cornerRadius = 10
        card.layer?.backgroundColor = NSColor.textColor.withAlphaComponent(0.05).cgColor
        for v in card.arrangedSubviews { v.widthAnchor.constraint(equalTo: card.widthAnchor).isActive = true }
        hfCard = card

        // job progress
        hfProgress = NSProgressIndicator()
        hfProgress.style = .bar
        hfProgress.controlSize = .small
        hfProgress.minValue = 0
        hfProgress.maxValue = 1
        hfProgress.translatesAutoresizingMaskIntoConstraints = false
        hfProgress.widthAnchor.constraint(equalToConstant: 64).isActive = true
        hfJobLabel = uiLabel("", 10.5, .regular, .secondaryLabelColor, mono: true)
        hfJobLabel.lineBreakMode = .byTruncatingMiddle
        hfJobLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        hfJobButton = rowButton("Cancel")
        let jobRow = hstack()
        jobRow.alignment = .centerY
        jobRow.spacing = 8
        jobRow.edgeInsets = NSEdgeInsets(top: 0, left: 2, bottom: 0, right: 0)
        jobRow.addView(hfProgress, in: .leading)
        jobRow.addView(hfJobLabel, in: .leading)
        jobRow.addView(hfJobButton, in: .trailing)
        hfJobRow = jobRow
    }

    private var hfRecentOnly: Bool {
        get { UserDefaults.standard.object(forKey: "hfRecentOnly") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "hfRecentOnly") }
    }

    /// Search Hugging Face for what's in the Library search box (now, or after a typing pause).
    private func searchHFFromLibrary(now: Bool) {
        hfDebounce?.invalidate()
        let q = libSearch.stringValue.trimmingCharacters(in: .whitespaces)
        if q.isEmpty || searchOnline.state != .on || libFilter.selectedSegment != 0 || (!now && q.count < 3) {
            hfExpanded = nil
            if !model.hfQuery.isEmpty || model.hfSearching || !model.hfResults.isEmpty { appDelegate?.searchHF("", recentOnly: hfRecentOnly) }
            return
        }
        if model.hfSearching || (!model.hfQuery.isEmpty && model.hfQuery != q) {
            appDelegate?.searchHF("", recentOnly: hfRecentOnly)
        }
        let run = { [weak self] in
            guard let self, self.searchOnline.state == .on, self.libFilter.selectedSegment == 0,
                  self.libSearch.stringValue.trimmingCharacters(in: .whitespaces) == q else { return }
            // already answered (and not failed): nothing to do
            if q == self.model.hfQuery, !self.model.hfSearching, self.model.hfError == nil, self.hfSearchedRecent == self.hfRecentOnly { return }
            self.hfSearchedRecent = self.hfRecentOnly
            self.appDelegate?.searchHF(q, recentOnly: self.hfRecentOnly)
        }
        if now { run() } else {
            hfDebounce = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: false) { _ in run() }
        }
    }

    @objc private func libSearchSubmitted() { searchHFFromLibrary(now: true) }

    @objc private func hfRecentToggled(_ sender: NSButton) {
        hfRecentOnly = sender.state == .on
        hfSearchedRecent = nil
        searchHFFromLibrary(now: true)
    }

    private func toggleHFResult(_ r: HFRepo) {
        if hfExpanded == r.id {
            hfExpanded = nil
        } else {
            hfExpanded = r.id
            appDelegate?.fetchHFDetail(r.id, format: r.format)
        }
        libSig = ""
        updateLibrary()
        updateHFCard()
        fitHeight()
    }

    @objc private func hfQuantPicked() { updateHFCard() }

    private var selectedQuant: HFQuant? {
        guard let detail = model.hfDetail, detail.id == hfExpanded,
              let tag = hfQuantPopup.selectedItem?.representedObject as? String else { return nil }
        return detail.quants.first { $0.tag == tag }
    }

    private func hfSend(to target: HFJob.Target) {
        guard let detail = model.hfDetail, let q = selectedQuant else { return }
        switch target {
        case .ollama: appDelegate?.pullToOllama(repo: detail.id, tag: q.tag)
        case .splash: appDelegate?.serveInSplash("\(detail.id):\(q.tag)")
        case .mlx:
            guard let server = appDelegate?.mlxServer(for: detail.architecture, vision: detail.vision) else { return }
            appDelegate?.downloadToMlx(repo: detail.id, sizeGB: q.sizeGB, server: server)
        }
    }

    /// Library keys and repos on disk, to mark Hugging Face results you already have.
    private var diskIDs: Set<String> {
        guard let snap = model.library else { return [] }
        return Set(snap.models.flatMap { m in [m.key] + (m.repo.map { [$0.lowercased()] } ?? []) })
    }

    private func onDisk(_ repo: String, tag: String? = nil) -> Bool {
        let ids = diskIDs
        guard let tag else { return ids.contains(repo.lowercased()) }
        return ids.contains("\(repo):\(tag)".lowercased())
    }

    /// One Hugging Face result: chevron, name, format, on-disk mark, downloads · age. Click to expand.
    private func makeHFResultRow(_ r: HFRepo, expanded: Bool, have: Bool) -> NSView {
        let row = HoverRowView()
        let h = hstack()
        h.alignment = .centerY
        h.spacing = 6
        h.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 10)
        h.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(h)
        NSLayoutConstraint.activate([
            h.topAnchor.constraint(equalTo: row.topAnchor),
            h.bottomAnchor.constraint(equalTo: row.bottomAnchor),
            h.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            h.trailingAnchor.constraint(equalTo: row.trailingAnchor),
        ])
        let disclosure = ClosureButton(title: "")
        disclosure.image = sysSymbol(expanded ? "chevron.down" : "chevron.right", fallback: "chevron.right", size: 10, weight: .semibold)
        disclosure.imagePosition = .imageOnly
        disclosure.isBordered = false
        disclosure.setAccessibilityLabel("\(expanded ? "Collapse" : "Show downloads for") \(r.id)")
        disclosure.onAction = { [weak self] in self?.toggleHFResult(r) }
        disclosure.translatesAutoresizingMaskIntoConstraints = false
        disclosure.widthAnchor.constraint(equalToConstant: 16).isActive = true
        h.addView(disclosure, in: .leading)

        // Preserve the complete repo ID; only its clip narrows alongside the fixed metadata.
        let badge = uiLabel(r.format.rawValue, 8.5, .bold, .secondaryLabelColor, mono: true)
        let mark = have ? uiLabel("on disk", 9.5, .semibold, .systemGreen) : nil
        let age = r.createdAt.map { " · " + PanelContentView.ago($0) } ?? ""
        let detail = uiLabel("\(AppDelegate.formatCount(r.downloads)) ↓\(age)", 10.5, .regular, .secondaryLabelColor, mono: true)
        let parts = r.id.split(separator: "/", maxSplits: 1).map(String.init)
        let nameAttrs: [NSAttributedString.Key: Any] = [.font: uiFont(12.5), .foregroundColor: NSColor.labelColor]
        let orgAttrs: [NSAttributedString.Key: Any] = [.font: uiFont(12), .foregroundColor: NSColor.secondaryLabelColor]
        let repoName = parts.last ?? r.id
        let org = parts.count == 2 ? parts[0] + "/" : ""
        let middle = NSMutableParagraphStyle()
        middle.lineBreakMode = .byClipping
        let text = NSMutableAttributedString(string: org, attributes: orgAttrs)
        text.append(NSAttributedString(string: repoName, attributes: nameAttrs))
        text.addAttribute(.paragraphStyle, value: middle, range: NSRange(location: 0, length: text.length))
        let name = NSTextField(labelWithAttributedString: text)
        let rel = RelativeDateTimeFormatter()
        rel.unitsStyle = .short
        name.toolTip = "\(r.id)\n\(r.downloads) downloads · \(r.likes) likes"
            + (r.createdAt.map { "\ncreated \(rel.localizedString(for: $0, relativeTo: Date()))" } ?? "")
            + (have ? "\nAlready on disk (see above)" : "")
        h.addView(row.makeNameClip(name), in: .leading)

        badge.wantsLayer = true
        badge.layer?.cornerRadius = 3.5
        badge.layer?.backgroundColor = NSColor.textColor.withAlphaComponent(0.08).cgColor
        badge.toolTip = r.format == .gguf ? "GGUF — for Ollama and Splash" : "MLX — served by mlx-lm / mlx-vlm"
        badge.setContentHuggingPriority(.required, for: .horizontal)
        badge.setContentCompressionResistancePriority(.required, for: .horizontal)
        h.addView(badge, in: .leading)
        if let mark {
            mark.setContentCompressionResistancePriority(.required, for: .horizontal)
            h.addView(mark, in: .leading)
        }

        detail.setContentHuggingPriority(.required, for: .horizontal)
        detail.setContentCompressionResistancePriority(.required, for: .horizontal)
        h.addView(detail, in: .trailing)

        let click = ClosureClickGesture { [weak self] in self?.toggleHFResult(r) }
        name.addGestureRecognizer(click)
        return row
    }

    /// The expanded card, updated in place: rebuilding would drop the quant selection.
    private func updateHFCard() {
        guard let id = hfExpanded else { return }
        let detail = model.hfDetail.flatMap { $0.id == id ? $0 : nil }

        // detail → quant popup, defaulting to a Q4_K_M-class quant
        let have = diskIDs
        let detailSig = detail.map { d in d.id + d.quants.map(\.tag).joined() + "\(have.count)" } ?? ""
        if detailSig != hfDetailSig {
            hfDetailSig = detailSig
            let previous = hfQuantPopup.selectedItem?.representedObject as? String
            hfQuantPopup.removeAllItems()
            for q in detail?.quants ?? [] {
                let mine = detail?.format == .mlx ? have.contains(id.lowercased()) : have.contains("\(id):\(q.tag)".lowercased())
                hfQuantPopup.addItem(withTitle: String(format: "%@  ·  %.1f GB", q.tag, q.sizeGB) + (mine ? "  ·  on disk" : ""))
                hfQuantPopup.lastItem?.representedObject = q.tag
            }
            let tags = detail?.quants.map(\.tag) ?? []
            if let previous, let i = tags.firstIndex(of: previous) {
                hfQuantPopup.selectItem(at: i)
            } else if let i = tags.firstIndex(where: { $0.uppercased().hasSuffix("Q4_K_M") })
                ?? tags.firstIndex(where: { $0.uppercased().contains("Q4") }) {
                hfQuantPopup.selectItem(at: i)
            }
        }
        hfQuantRow.isHidden = detail?.quants.isEmpty ?? true

        var status = ""
        if detail == nil { status = model.hfDetailError ?? "Reading repo…" }
        else if let err = model.hfDetailError { status = err }
        hfCardStatus.stringValue = status
        hfCardStatus.textColor = model.hfDetailError != nil ? .systemOrange : .secondaryLabelColor
        hfCardStatusRow.isHidden = status.isEmpty

        // info + target buttons
        let q = selectedQuant
        hfActionRow.isHidden = q == nil
        if let detail, let q {
            var parts: [String] = []
            if let arch = detail.architecture { parts.append(arch) }
            if let ctx = detail.contextTokens { parts.append("\(AppDelegate.formatTokens(ctx)) ctx") }
            let budget = model.totalGB * 0.75
            var color = NSColor.secondaryLabelColor
            if q.sizeGB > budget {
                parts.append("above memory budget")
                color = .systemOrange
            } else if q.sizeGB + model.llmGB > budget {
                parts.append("eject others first")
                color = .systemOrange
            } else {
                parts.append("weights fit")
            }
            hfInfoLabel.stringValue = parts.joined(separator: " · ")
            hfInfoLabel.textColor = color
            hfInfoLabel.toolTip = String(format: "%@:%@ · %.1f GB weights\nBudget ≈ %.0f GB (75%% of RAM); models use %.1f GB. Context and runtime memory are additional.",
                                         detail.id, q.tag, q.sizeGB, budget, model.llmGB)

            let isMlx = detail.format == .mlx
            hfOllamaButton.isHidden = isMlx
            hfSplashButton.isHidden = isMlx
            hfMlxButton.isHidden = !isMlx
            let server = isMlx ? appDelegate?.mlxServer(for: detail.architecture, vision: detail.vision) : nil
            hfMlxButton.isEnabled = server != nil && model.startBlocker(.mlx) == nil && appDelegate?.hasMlxEnv == true
            hfMlxButton.toolTip = server == nil
                ? "The MLX venv can't run model type \(detail.architecture ?? "?") — update mlx-lm / mlx-vlm"
                : "Download \(detail.id) (\(String(format: "%.1f GB", q.sizeGB))) and serve it with \(server!) on :\(AppDelegate.panelMlxPort) — replaces the model running there"

            hfOllamaButton.isEnabled = model.ollamaUp && model.startBlocker(.ollama) == nil
            hfOllamaButton.toolTip = model.ollamaUp
                ? "Download hf.co/\(detail.id):\(q.tag) into Ollama, then load it"
                : "Ollama isn't running"
            let arch = detail.architecture
            let splashOK = arch.flatMap { appDelegate?.splashArchitectures?.contains($0) } ?? true
            hfSplashButton.isEnabled = splashOK && model.startBlocker(.splash) == nil && hasSplash
            hfSplashButton.toolTip = !splashOK
                ? "The selected engine doesn't support architecture \(arch ?? "?")"
                : "Serve \(detail.id):\(q.tag) on :\(AppDelegate.panelSplashPort) — replaces the model running there"
                    + (arch == nil ? "\nArchitecture unknown — Splash may reject it" : "")
        }
    }

    /// Download or start progress, pinned at the top of the Library tab.
    private func updateHFJob() {
        let job = model.jobs.displayed
        let jobActive = job.map { !$0.done && !$0.failed } ?? false
        hfJobRow.isHidden = job == nil
        guard let job else { return }
        hfJobButton.onAction = { [weak self] in self?.appDelegate?.cancelHFJob(job.id) }
        if let f = job.fraction {
            hfProgress.isIndeterminate = false
            hfProgress.stopAnimation(nil)
            hfProgress.doubleValue = f
        } else {
            hfProgress.isIndeterminate = true
            if jobActive { hfProgress.startAnimation(nil) } else { hfProgress.stopAnimation(nil) }
        }
        hfProgress.isHidden = !jobActive && job.fraction == nil
        hfJobLabel.stringValue = "\(job.target.rawValue): \(job.status)"
        hfJobLabel.toolTip = "\(job.model)\n\(job.status)"
        hfJobLabel.textColor = job.failed ? .systemOrange : .secondaryLabelColor
        hfJobButton.title = jobActive ? "Cancel" : "Clear"
        hfJobButton.toolTip = !jobActive ? "Dismiss"
            : job.target == .splash ? "Stop the Splash server that is starting"
            : job.target == .mlx && job.started != nil ? "Stop the MLX server that is starting"
            : "Stop the download (it resumes next time)"
    }

    // MARK: refresh

    private var pressureSymbolName: String {
        switch model.pressureLevel {
        case 1: return "gauge.with.dots.needle.33percent"
        case 2: return "gauge.with.dots.needle.67percent"
        default: return "gauge.with.dots.needle.100percent"
        }
    }

    func rebuild() {
        guard let app = appDelegate else { return }
        let issue = model.operationError
        if errorMessage.stringValue != (issue ?? "") {
            errorMessage.stringValue = issue ?? ""
            errorMessage.toolTip = issue
        }
        errorStrip.isHidden = issue == nil
        if tab == .library {
            updateLibrary(); updateHFJob(); updateHFCard()
            fitHeight()
            return
        }
        if tab == .engines {
            updateEngines()
            fitHeight()
            return
        }
        let activity = RuntimeActivity(app: app)
        model.activity = activity
        if activity.missingMemory {
            heroValueLabel.stringValue = model.llmGB == 0 ? "—" : String(format: "≥ %.1f", model.llmGB)
        } else { heroValueLabel.stringValue = String(format: "%.1f", model.llmGB) }
        heroValueLabel.toolTip = activity.missingMemory ? "Some engines don’t report model memory. Only known local usage is counted." : nil

        let pc = model.pressureColor
        pressureChip.layer?.backgroundColor = chipFill(pc)
        pressureChipLabel.stringValue = model.pressureText
        pressureChipSymbol.contentTintColor = pc
        pressureChipSymbol.image = sysSymbol(pressureSymbolName, fallback: "gauge", size: 11, weight: .semibold)

        if model.swapGB > 16 {
            swapChip.isHidden = false
            swapChip.layer?.backgroundColor = chipFill(.systemOrange)
            swapChipLabel.stringValue = String(format: "Swap %.1f GB", model.swapGB)
        } else {
            swapChip.isHidden = true
        }
        graphView.needsDisplay = true

        let used = model.appGB + model.wiredGB + model.compressedGB
        let amounts = workspace ? [used, model.wiredGB, model.compressedGB, model.freeGB, model.swapGB] : [used, model.freeGB, model.swapGB]
        for (label, amount) in zip(memoryValues, amounts) {
            label.stringValue = String(format: "%.1f GB", amount)
        }
        let measured = model.llmGB == 0 && activity.missingMemory ? "Unknown" : heroValueLabel.stringValue + " GB"
        let summary = String(format: "Used %.1f · Wired %.1f · Compressed %.1f · Free %.1f · Swap %.1f GB — Models %@",
                             used, model.wiredGB, model.compressedGB, model.freeGB, model.swapGB, measured)
        graphCard.toolTip = summary
        graphView.setAccessibilityValue(summary)
        if let note = managerNote {
            let jobs = model.jobs.running.count
            let updates = model.engines.values.filter(\.updateAvailable).count
            var text = model.library.map { "\($0.models.count) model\($0.models.count == 1 ? "" : "s") on disk" } ?? "Scanning library…"
            if jobs > 0 { text = "\(jobs) active download\(jobs == 1 ? "" : "s")" }
            else if updates > 0 { text += " · \(updates) update\(updates == 1 ? "" : "s")" }
            note.stringValue = text
        }

        let names = activity.engines.map { RuntimeCatalog.descriptor($0).name }
        runtimeSummary.stringValue = names.isEmpty ? "No engines detected" : names.joined(separator: " · ")
        runtimeSummary.toolTip = "Installed or connected engines: " + names.joined(separator: ", ")
        activeMeta.stringValue = activity.modelCount == 0 ? "" : "\(activity.modelCount) active"
        let api = app.localAPI
        let endpoint = "127.0.0.1:\(api.port)/v1"
        switch api.phase {
        case .stopped: apiLabel.stringValue = "Local API · Off" + (api.error.map { " · \($0)" } ?? "")
        case .starting: apiLabel.stringValue = "Local API · Starting…"
        case .listening:
            let status = api.busy ? " · Busy" : api.error.map { " · \($0)" } ?? ""
            apiLabel.stringValue = "Local API · \(endpoint)" + status
        case .stopping: apiLabel.stringValue = "Local API · Stopping…"
        }
        apiLabel.toolTip = api.error ?? (api.phase == .listening ? "http://\(endpoint) · OpenAI-compatible chat on this Mac" : nil)
        apiLabel.textColor = api.error == nil || api.busy ? .labelColor : .systemOrange
        apiCancel.isHidden = !api.busy || api.phase == .stopping
        apiCopy.isHidden = api.phase != .listening || (!workspace && api.busy)
        apiButton.title = api.phase == .stopped ? "Start…" : "Stop…"
        apiButton.setAccessibilityLabel(api.phase == .stopped ? "Start Local API" : "Stop Local API")
        apiButton.isEnabled = api.phase == .listening || api.phase == .stopped
        updateFlush()

        // rows — rebuild (with a soft fade) only when structure changes; text-only
        // updates (eject countdown, live memory) rewrite labels in place.
        let recentSpecs = (UserDefaults.standard.object(forKey: "showQuickLoad") as? Bool ?? true) ? buildRecentSpecs() : []
        recentSection.isHidden = recentSpecs.isEmpty
        var activeSpecs = activity.items.map { activeSpec($0, app: app) }
        if app.preparingModel { activeSpecs.append(placeholder("preflight", "Checking model…", hint: "Verifying model, runtime and available memory")) }
        if let job = model.tuningJob { activeSpecs.append(placeholder("enhancement", job, hint: "Manage this operation in Enhancements")) }
        if activeSpecs.isEmpty {
            activeSpecs = [placeholder("empty", "No active models", hint: "Choose Load Model to start a session.")]
        }
        let allSpecs = recentSpecs + activeSpecs
        let sig = allSpecs.map(\.sig).joined(separator: "\u{1}")
        if sig != lastRowSig {
            lastRowSig = sig
            rowCache.removeAll()
            swapRows(recentRows, specs: recentSpecs)
            swapRows(activeRows, specs: activeSpecs)
        } else {
            for spec in allSpecs {
                if case let .model(r) = spec.kind { (rowCache[spec.key] as? ModelRowView)?.update(r) }
            }
        }
        fitHeight()
    }

    // MARK: tabs

    func suspendPage() {
        hfDebounce?.invalidate()
        hfDebounce = nil
        if pendingDelete?.busy != true { pendingDelete = nil; libSig = "" }
        if pendingEngineRemoval?.busy != true { pendingEngineRemoval = nil; engSig = "" }
        flushConfirming = false
    }

    func show(_ destination: Tab, search: Bool = false) {
        tab = destination
        if tab == .library, !LibraryStore.readOnly {
            let online = !UserDefaults.standard.bool(forKey: "localSearchOnly")
            if (searchOnline.state == .on) != online {
                searchOnline.state = online ? .on : .off
                libSearch.placeholderString = online && searchOnline.isEnabled ? "Search models and Hugging Face" : "Search this Mac"
                if !online { searchHFFromLibrary(now: false) }
            }
        }
        applyTab()
        if tab == .library, model.library.map({ Date().timeIntervalSince($0.scannedAt) > 20 }) ?? true {
            appDelegate?.rescanLibrary()
        }
        rebuild()
        if tab == .library && search { libSearch.selectText(nil) }
        if tab == .engines { refreshEnginesIfStale() }
    }

    private func refreshEnginesIfStale() {
        guard let app = appDelegate else { return }
        if model.enginesScannedAt.map({ Date().timeIntervalSince($0) > 30 }) ?? true {
            app.rescanEngines { [weak app] in
                if app?.enginesStale(hours: 12) == true { app?.checkEngineUpdates() }
            }
        } else if app.enginesStale(hours: 12) {
            app.checkEngineUpdates()
        }
    }

    private func applyTab() {
        for page in Tab.allCases where page.rawValue < tabStacks.count {
            if let container = pages[page] { container.scroll.isHidden = page != tab }
            else { tabStacks[page.rawValue].isHidden = page != tab }
        }
        graphView.updateAnimation()
        if tab == .library { libSig = "" }
        if tab == .engines { engSig = "" }
    }

    static func formatBytes(_ b: Double) -> String {
        let gb = b / 1_073_741_824
        if gb >= 1000 { return String(format: "%.1f TB", gb / 1024) }
        return gb >= 100 ? String(format: "%.0f GB", gb) : String(format: "%.1f GB", gb)
    }

    /// "now", "12m", "3h", "5d", "6w" — compact, for rows.
    static func ago(_ date: Date) -> String {
        let s = max(0, Date().timeIntervalSince(date))
        if s < 60 { return "now" }
        if s < 3600 { return "\(Int(s / 60))m" }
        if s < 86_400 { return "\(Int(s / 3600))h" }
        if s < 14 * 86_400 { return "\(Int(s / 86_400))d" }
        return "\(Int(s / (7 * 86_400)))w"
    }

    private static func loadTitle(_ inst: LibraryInstance) -> String {
        switch inst.backend {
        case .ollama: return "Ollama"
        case .mlx: return "MLX :\(AppDelegate.panelMlxPort)"
        case .splash: return inst.place
        case .hf: return "Splash (from HF cache)"
        }
    }

    // MARK: recent
    private var hasSplash: Bool {
        AppDelegate.splishRoot != nil || FileManager.default.isExecutableFile(atPath: AppDelegate.splashCLI)
    }

    private func canLoad(_ instance: LibraryInstance) -> Bool {
        switch instance.backend {
        case .ollama: return model.ollamaUp && !model.pendingLoads.contains(instance.ref) && model.startBlocker(.ollama) == nil
        case .mlx: return instance.server != nil && appDelegate?.hasMlxEnv == true && model.startBlocker(.mlx) == nil
        case .splash:
            let installed = instance.place == "Splish" ? AppDelegate.splishRoot != nil : FileManager.default.isExecutableFile(atPath: AppDelegate.splashCLI)
            return installed && model.startBlocker(.splash) == nil
        case .hf: return hasSplash && model.startBlocker(.splash) == nil
        }
    }

    private func buildRecentSpecs() -> [RowSpec] {
        guard let app = appDelegate else { return [] }
        return app.recentItems().map { it in
            let inst = it.instance
            let detail = PanelContentView.loadTitle(inst) + (it.lastUsed.map { " · \(PanelContentView.ago($0))" } ?? "")
            return RowSpec(key: "recent:\(it.key)", kind: .model(ModelRow(
                dot: it.favorite ? .systemYellow : .tertiaryLabelColor, hollow: !it.favorite,
                name: it.name, detail: detail,
                action: RowAction(title: "Load", enabled: canLoad(inst), tooltip: "Load in \(PanelContentView.loadTitle(inst))",
                                  run: { [weak app] in app?.loadInstance(inst) }),
                info: "\(it.name)\n\(inst.place): \(inst.ref)" + (it.favorite ? "\n★ Favorite" : ""))))
        }
    }

    // MARK: engines

    private func buildEngines(in eng: NSStackView) {
        engineFilter = NSSegmentedControl(labels: ["Installed", "Available", "Connected"], trackingMode: .selectOne,
                                          target: self, action: #selector(changeEngineFilter))
        engineFilter.selectedSegment = 0
        engineFilter.setAccessibilityLabel("Engine inventory")
        engineFilter.segmentDistribution = .fillEqually
        let connect = rowButton("Add Profile…")
        connect.onAction = { [weak self] in
            guard let self, let app = self.appDelegate, let window = self.window else { return }
            ServerProfileEditor.present(app: app, window: window)
        }
        let filter = hstack()
        filter.alignment = .centerY
        filter.addView(engineFilter, in: .leading)
        automaticUpdateButton = rowButton("Automatic Updates…", width: 132)
        automaticUpdateButton.onAction = { [weak self] in
            guard let self, let window = self.window else { return }
            self.appDelegate?.showEngineUpdates(in: window)
        }
        filter.addView(automaticUpdateButton, in: .trailing)
        filter.addView(connect, in: .trailing)
        addFull(filter, to: eng, after: 16)
        let check = rowButton("Check for Updates", width: 112)
        check.onAction = { [weak self] in self?.appDelegate?.checkEngineUpdates() }
        engCheckButton = check
        let (header, meta) = makeSectionHeader("Engines", accessory: check)
        engMetaLabel = meta
        addFull(header, to: eng, after: 8)

        engList = NSStackView()
        engList.orientation = .vertical
        engList.alignment = .width
        engList.spacing = 6
        addFull(engList, to: eng, after: 10)

        // which engine serves Splash models, when both are installed
        engChoice = NSSegmentedControl(labels: ["Splash", "Splish"], trackingMode: .selectOne,
                                       target: self, action: #selector(engineChoiceChanged))
        engChoice.controlSize = .small
        engChoice.font = uiFont(10.5, .medium)
        engChoice.setContentHuggingPriority(.required, for: .horizontal)
        let choiceRow = hstack()
        choiceRow.alignment = .centerY
        choiceRow.spacing = 8
        choiceRow.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 0)
        let choiceLabel = uiLabel("Run Splash models with", 11.5, .regular, .secondaryLabelColor)
        choiceLabel.toolTip = "Load and Start use this engine for models installed in both.\nA model installed in only one store runs with that engine."
        choiceRow.addView(choiceLabel, in: .leading)
        choiceRow.addView(engChoice, in: .trailing)
        engChoiceRow = choiceRow
        addFull(choiceRow, to: eng, after: 8)

        let note = uiLabel("Removing an engine keeps your downloaded models. Review the files and background servers before confirming.",
                           11, .regular, .secondaryLabelColor)
        engineNote = note
        note.lineBreakMode = .byWordWrapping
        note.maximumNumberOfLines = 3
        note.preferredMaxLayoutWidth = 500
        addFull(note, to: eng, after: 4)
    }

    @objc private func changeEngineFilter() {
        if pendingEngineRemoval?.busy != true { pendingEngineRemoval = nil }
        pages[.engines]?.scroll.contentView.scroll(to: .zero)
        updateEngines()
        fitHeight()
    }

    @objc private func engineChoiceChanged() {
        UserDefaults.standard.set(engChoice.selectedSegment == 1 ? "Splish" : "Splash", forKey: "splashEngine")
    }

    private func updateEngines() {
        guard let app = appDelegate else { return }
        if model.engineChecking {
            engMetaLabel.stringValue = "checking…"
        } else if let at = app.enginesCheckedAt {
            engMetaLabel.stringValue = "checked \(PanelContentView.ago(at))" + (PanelContentView.ago(at) == "now" ? "" : " ago")
        } else {
            engMetaLabel.stringValue = "not checked yet"
        }
        engCheckButton.isEnabled = !model.engineChecking && !model.engines.isEmpty
        let both = model.engines[.splash]?.installed == true && model.engines[.splish]?.installed == true
        let filter = engineFilter.selectedSegment
        engChoiceRow.isHidden = !both || filter != 0
        engCheckButton.isHidden = filter != 0
        automaticUpdateButton.isHidden = filter != 0
        automaticUpdateButton.isEnabled = !model.engines.isEmpty
        engMetaLabel.isHidden = filter != 0
        engineNote.isHidden = filter != 0
        engChoice.selectedSegment = app.preferredSplashEngine == "Splish" ? 1 : 0

        var sig = "\(model.enginesScannedAt?.timeIntervalSince1970 ?? 0)|\(model.engineChecking)|"
        for k in EngineKind.allCases {
            let st = model.engines[k]
            sig += "\(k):\(st?.installed ?? false):\(st?.version ?? ""):\(st?.updateText ?? ""):\(app.engineUse(k).text):"
            sig += "\(app.engineBlocker(k, removing: false) ?? ""):\(app.engineBlocker(k, removing: true) ?? "");"
            if let st { sig += "auto:\(app.automaticUpdates.status(for: st) ?? "");" }
            if let j = model.engineJobs[k] {
                sig += "job:\(j.id):\(j.action):\(j.step):\(j.failed):\(j.error ?? "");"
            }
        }
        if let p = pendingEngineRemoval { sig += "rm:\(p.id):\(p.kind):\(p.plan != nil):\(p.busy):\(p.error ?? "")" }
        sig += "|\(app.packageOperation?.rawValue ?? "")|\(app.runtimeHub.busyLocally)|\(model.jobs.busy)|\(model.deleting)"
        sig += "|\(filter)|\(app.runtimeHub.configurationError ?? "")|\(app.localAPI.phase)|\(app.localAPI.port)"
        sig += "|\(app.preparingModel)"
        for profile in app.runtimeHub.profiles {
            let observation = app.runtimeHub.observations[profile.id]
            sig += "|\(profile.id):\(profile.endpoint):\(profile.engine):\(profile.model ?? ""):\(profile.executable ?? ""):\(profile.context ?? 0)"
            sig += "|\(observation?.health.rawValue ?? ""):\(observation?.loaded ?? []):\(app.runtimeHub.pid(profile.id) ?? 0):\(app.runtimeHub.errors[profile.id] ?? "")"
            if filter == 2 {
                sig += "|\(observation?.models ?? []):\(observation?.message ?? ""):\(app.runtimeHub.isChanging(profile.id)):\(app.runtimeHub.canCancelRequest(profile.id))"
            }
        }
        if filter == 2 { sig += "|\(model.ollamaUp)|\(model.activity.items.map(\.key))" }
        guard sig != engSig else { return }
        engSig = sig

        engList.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard !model.engines.isEmpty || filter == 2 else {
            let row = ModelRowView(ModelRow(dot: .tertiaryLabelColor, hollow: true, name: "Looking for engines…", dimName: true))
            engList.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: engList.widthAnchor).isActive = true
            return
        }
        for k in EngineKind.allCases {
            guard let st = model.engines[k], filter != 2, st.installed == (filter == 0) else { continue }
            let v: NSView
            if let p = pendingEngineRemoval, p.kind == k { v = makeEngineRemovalRow(st, p) } else { v = makeEngineRow(st) }
            engList.addArrangedSubview(v)
            v.widthAnchor.constraint(equalTo: engList.widthAnchor).isActive = true
        }
        appendRuntimes(app)
        if engList.arrangedSubviews.isEmpty {
            let text = filter == 2 ? "No servers connected. Add a profile to monitor a server." : "No installed engines. Choose Available to get started."
            addFull(uiLabel(text, 13, .regular, .secondaryLabelColor), to: engList, after: 8)
        }
    }

    private func appendRuntimes(_ app: AppDelegate) {
        func section(_ title: String) {
            let h = hstack()
            h.edgeInsets = NSEdgeInsets(top: 14, left: 0, bottom: 3, right: 0)
            h.addArrangedSubview(uiLabel(title, 15, .semibold))
            addFull(h, to: engList, after: 6)
        }
        func row(_ title: String, _ subtitle: String, symbol: String, action: NSView, extra: NSView? = nil) {
            let container = HoverRowView(height: 62)
            let icon = NSImageView(image: sysSymbol(symbol, fallback: "cpu", size: 16) ?? NSImage())
            icon.contentTintColor = .secondaryLabelColor
            icon.widthAnchor.constraint(equalToConstant: 22).isActive = true
            let detail = uiLabel(subtitle, 12, .regular, .secondaryLabelColor)
            detail.lineBreakMode = .byTruncatingMiddle
            detail.toolTip = subtitle
            detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let name = uiLabel(title, 13.5, .semibold)
            name.lineBreakMode = .byTruncatingTail
            name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            name.toolTip = title
            let identity = NSStackView(views: [name, detail])
            identity.orientation = .vertical
            identity.alignment = .leading
            identity.spacing = 3
            let h = NSStackView(views: [icon, identity, NSView(), action])
            if let extra { h.addArrangedSubview(extra) }
            h.alignment = .centerY
            h.spacing = 10
            h.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(h)
            NSLayoutConstraint.activate([h.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
                                         h.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
                                         h.centerYAnchor.constraint(equalTo: container.centerYAnchor),
                                         name.widthAnchor.constraint(lessThanOrEqualTo: identity.widthAnchor),
                                         detail.widthAnchor.constraint(lessThanOrEqualTo: identity.widthAnchor)])
            addFull(container, to: engList, after: 6)
        }
        func connect(_ engine: RuntimeID, installation: RuntimeInstallation? = nil) -> ClosureButton {
            let button = rowButton("Connect…")
            let name = installation?.llamaBuild == .dory ? "llama.cpp for Dory2" : RuntimeCatalog.descriptor(engine).name
            button.setAccessibilityLabel("Connect \(name)")
            button.onAction = { [weak app, weak self] in
                guard let app, let window = self?.window else { return }
                ServerProfileEditor.present(app: app, window: window, engine: engine, installation: installation)
            }
            return button
        }
        let hub = app.runtimeHub
        let filter = engineFilter.selectedSegment
        if filter == 2 {
            if let issue = hub.configurationError { addFull(uiLabel(issue, 12, .regular, .systemOrange), to: engList, after: 8) }
            if model.ollamaUp || !model.activity.items.isEmpty || app.localAPI.phase != .stopped {
                let show = rowButton("Running")
                show.onAction = { [weak app] in app?.showManager(.running) }
                var names = Set(model.activity.items.map(\.engine))
                if model.ollamaUp { names.insert(.ollama) }
                var servers = names.map { RuntimeCatalog.descriptor($0).name }.sorted()
                if app.localAPI.phase != .stopped { servers.append("Local API :\(app.localAPI.port)") }
                row("Live services", servers.joined(separator: " · "), symbol: "waveform.path.ecg", action: show)
            }
            if !hub.profiles.isEmpty { section("Server Profiles") }
            for profile in hub.profiles {
                let id = profile.id
                let status = hub.observations[id]
                let title = "\(id) · \(RuntimeCatalog.descriptor(profile.engine).name)"
                let state = status?.health.rawValue.capitalized ?? "Checking…"
                let location = profile.isLocal ? ":\(profile.port)" : "Remote · Read Only"
                let loaded = status?.loaded ?? []
                let summary = loaded.isEmpty ? "\(status?.models.count ?? 0) advertised" : loaded.joined(separator: ", ")
                let edit = rowButton("Edit…")
                edit.isHidden = hub.temporary.contains(id)
                edit.setAccessibilityLabel("Edit \(id)")
                edit.onAction = { [weak self, weak app] in
                    guard let app, let window = self?.window else { return }
                    ServerProfileEditor.present(app: app, window: window, editing: profile)
                }
                let more = NSPopUpButton(frame: .zero, pullsDown: true)
                more.controlSize = .small
                more.setAccessibilityLabel("Actions for \(id)")
                more.menu = app.runtimeMenu(only: profile)
                row(title, "\(state) · \(location) · " + (hub.errors[id] ?? summary), symbol: profile.isLocal ? "server.rack" : "network", action: edit, extra: more)
            }
            return
        }
        let builds = LlamaBuild.allCases.filter { build in
            hub.installations.contains(where: { $0.llamaBuild == build }) == (filter == 0)
        }
        if !builds.isEmpty { section("Managed Runtimes") }
        for build in builds {
            let installed = app.runtimeHub.installations.first { $0.llamaBuild == build }
            let title = build == .standard ? "llama.cpp" : "llama.cpp for Dory2"
            let description = build == .standard ? "Apple silicon · GGUF models" : "Metal · Dory2 loop controls · Requires CMake"
            let busy = app.packageOperation == build
            let action = rowButton(busy ? "Working…" : installed == nil ? "Install…" : "Remove…")
            let blocker = app.packageBlocker(build, removing: installed != nil)
            action.isEnabled = blocker == nil
            action.toolTip = blocker ?? "\(action.title) \(title)"
            action.setAccessibilityLabel("\(action.title) \(title)")
            action.onAction = { [weak self, weak app] in
                guard let window = self?.window else { return }
                app?.confirmPackageChange(build, removing: installed != nil, window: window)
            }
            row(title, "\(build.version) · " + (installed.map { EngineScanner.tilde($0.path) } ?? description), symbol: "cpu",
                action: action, extra: installed == nil ? nil : connect(.llamaCPP, installation: installed))
        }
        if filter == 1 {
            section("Other Engines & Servers")
            let installed = Set(hub.installations.map(\.engine))
            let catalog = RuntimeCatalog.all.filter { $0.family != .builtIn && $0.id != .llamaCPP && !installed.contains($0.id) }
            for entry in catalog.sorted(by: { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) {
                let support = entry.actions.contains(.start) ? "Local launch or connection" : entry.actions.contains(.load) ? "Connect and load models" : "Monitor a server"
                let requirement = entry.actions.contains(.start) && entry.minimumMacOS > 26 ? " · Launch requires macOS \(entry.minimumMacOS)" : ""
                let link = rowButton("Website")
                link.setAccessibilityLabel("Visit \(entry.name) website")
                link.onAction = {
                    if let address = entry.homepage, let url = URL(string: address), url.scheme == "https" { NSWorkspace.shared.open(url) }
                }
                row(entry.name, support + requirement, symbol: entry.family == .router ? "network" : "cpu", action: link, extra: connect(entry.id))
            }
            return
        }
        let strataApps = hub.installations.filter { $0.engine == .strata && $0.path.hasSuffix(".app") }
        let other = hub.installations.filter { item in
            item.llamaBuild == nil && RuntimeCatalog.descriptor(item.engine).family != .builtIn &&
                !strataApps.contains(where: { item.path.hasPrefix($0.path + "/Contents/") })
        }
        if !other.isEmpty { section("Local Engines & Servers") }
        for installation in other {
            let title = RuntimeCatalog.descriptor(installation.engine).name + (installation.version.map { " · " + $0 } ?? "")
            let desktop = installation.path.hasSuffix(".app")
            let action = rowButton(desktop ? "Open" : "Show in Finder")
            action.setAccessibilityLabel(desktop ? "Open \(title)" : "Show \(title) in Finder")
            action.onAction = {
                let url = URL(fileURLWithPath: installation.path)
                if desktop { NSWorkspace.shared.openApplication(at: url, configuration: .init(), completionHandler: nil) }
                else { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
            row(title, EngineScanner.tilde(installation.path), symbol: "externaldrive", action: action, extra: connect(installation.engine, installation: installation))
        }
    }

    private func makeEngineRow(_ st: EngineState) -> NSView {
        guard let app = appDelegate else { return NSView() }
        let k = st.kind
        let job = model.engineJobs[k]
        let use = app.engineUse(k)
        let row = HoverRowView(height: 62)
        let h = hstack()
        h.alignment = .centerY
        h.spacing = 8
        h.edgeInsets = NSEdgeInsets(top: 5, left: 10, bottom: 5, right: 4)
        h.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(h)
        NSLayoutConstraint.activate([
            h.topAnchor.constraint(equalTo: row.topAnchor),
            h.bottomAnchor.constraint(equalTo: row.bottomAnchor),
            h.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            h.trailingAnchor.constraint(equalTo: row.trailingAnchor),
        ])

        // dot: green while serving, grey when installed, a ring when not
        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3.5
        if st.installed {
            dot.layer?.backgroundColor = (use.running ? NSColor.systemGreen : NSColor.tertiaryLabelColor).cgColor
        } else {
            dot.layer?.borderWidth = 1
            dot.layer?.borderColor = NSColor.secondaryLabelColor.cgColor
        }
        dot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([dot.widthAnchor.constraint(equalToConstant: 7), dot.heightAnchor.constraint(equalToConstant: 7)])
        h.addView(dot, in: .leading)

        // line 1: name, version, update chip
        let top = hstack()
        top.alignment = .firstBaseline
        top.spacing = 6
        top.addArrangedSubview(uiLabel(k.rawValue, 13.5, .semibold, st.installed ? .labelColor : .secondaryLabelColor))
        if st.installed {
            var version = st.version ?? "unknown version"
            if k == .splish, let date = st.extra { version += " · \(date)" }
            let vl = uiLabel(version, 10.5, .regular, .secondaryLabelColor, mono: true)
            vl.lineBreakMode = .byTruncatingTail
            vl.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(500), for: .horizontal)
            if k == .mlx, let extra = st.extra, !extra.isEmpty { vl.toolTip = "mlx-lm \(st.version ?? "?") · \(extra)" }
            top.addArrangedSubview(vl)
        }
        if let up = st.updateText {
            let chip = uiLabel("↑ \(up)", 10, .semibold, .controlAccentColor, mono: true)
            chip.lineBreakMode = .byTruncatingTail
            chip.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            chip.toolTip = k == .splish ? "Upstream is at \(st.latest ?? "?")"
                : k == .mlx ? "Updates: " + st.newerPackages.sorted { $0.key < $1.key }.map { "\($0.key) \(st.packages[$0.key] ?? "?") → \($0.value)" }.joined(separator: ", ")
                : "Update available: \(up)"
            top.addArrangedSubview(chip)
        }

        // line 2: what's going on, or where it lives
        let line2 = hstack()
        line2.alignment = .centerY
        line2.spacing = 5
        var detail: String
        var color = NSColor.secondaryLabelColor
        if let job, job.failed {
            detail = "\(job.action) failed: \(job.error ?? "see the log")"
            color = .systemOrange
        } else if let job {
            let spin = NSProgressIndicator()
            spin.style = .spinning
            spin.controlSize = .small
            spin.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([spin.widthAnchor.constraint(equalToConstant: 11), spin.heightAnchor.constraint(equalToConstant: 11)])
            spin.startAnimation(nil)
            line2.addArrangedSubview(spin)
            detail = (app.automaticUpdates.active?.kind == k ? "Auto-update · " : "") + job.step
        } else if !st.installed {
            detail = k.blurb
            color = .secondaryLabelColor
        } else {
            var parts = [st.root.map(EngineScanner.tilde) ?? "?"]
            if st.bytes > 0 { parts.append(PanelContentView.formatBytes(st.bytes)) }
            parts.append(use.text)
            if st.method == .homebrew { parts.append("Homebrew") }
            if st.method == .other { parts.append("installed outside the panel") }
            if k == .splish { parts.append("On hiatus · prefer Splash") }
            if let status = app.automaticUpdates.status(for: st) { parts.append(status) }
            detail = parts.joined(separator: " · ")
        }
        let dl = uiLabel(detail, 12, .regular, color)
        dl.lineBreakMode = .byTruncatingMiddle
        dl.toolTip = detail
        dl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        line2.addArrangedSubview(dl)

        let text = NSStackView(views: [top, line2])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        h.addView(text, in: .leading)

        // action: Install, Update, or Dismiss after a failure
        if let job, job.failed {
            let b = rowButton("Dismiss")
            b.onAction = { [weak self] in
                guard let self, self.model.engineJobs[k]?.id == job.id,
                      self.model.engineJobs[k]?.failed == true else { return }
                self.model.engineJobs[k] = nil
                self.engSig = ""
                self.updateEngines()
            }
            h.addView(b, in: .trailing)
        } else if job == nil, !st.installed || (st.managed && st.updateAvailable) {
            let b = rowButton(st.installed ? "Update" : "Install")
            let blocker = app.engineBlocker(k, removing: false)
            b.isEnabled = blocker == nil
            var tip = blocker ?? (st.installed ? "Update \(k.rawValue) to \(st.updateText ?? "the latest")" : "Install \(k.rawValue)")
            if blocker == nil {
                switch k {
                case .ollama where st.installed:
                    tip += "\nQuits and restarts Ollama" + (model.loaded.isEmpty ? "" : " — loaded models unload")
                case .ollama: tip += "\nDownloads Ollama.app into /Applications"
                case .splash where !st.installed: tip += "\nUnpacks the release in ~/splash-<version> and adds the splash command to ~/.local/bin"
                case .splash where st.method == .release: tip += "\nThe old release folder goes to the Trash"
                case .splish: tip += "\nPulls and builds from source (a few minutes; needs Xcode)"
                case .mlx where !st.installed: tip += "\nCreates a Python environment in ~/.venv-mlx"
                default: break
                }
            }
            b.toolTip = tip
            b.onAction = { [weak app] in app?.installOrUpdateEngine(k) }
            h.addView(b, in: .trailing)
        }

        let more = NSPopUpButton(frame: .zero, pullsDown: true)
        more.isBordered = false
        more.controlSize = .small
        (more.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
        more.menu = engineMenu(st)
        more.setAccessibilityLabel("Options for \(k.rawValue)")
        more.toolTip = "Reveal, release notes, log, remove"
        more.translatesAutoresizingMaskIntoConstraints = false
        more.widthAnchor.constraint(equalToConstant: 26).isActive = true
        h.addView(more, in: .trailing)
        return row
    }

    private func engineMenu(_ st: EngineState) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let title = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        title.image = sysSymbol("ellipsis.circle", fallback: "ellipsis", size: 12)
        menu.addItem(title)
        guard let app = appDelegate else { return menu }
        let k = st.kind
        let idle = model.engineJobs[k]?.failed ?? true
        if st.installed, !st.updateAvailable, st.managed {
            let again = k == .splish ? "Rebuild" : "Reinstall"
            if k == .splish || k == .mlx {
                menu.addItem(menuItem(again, enabled: idle && app.engineBlocker(k, removing: false) == nil) { [weak app] in
                    app?.installOrUpdateEngine(k)
                })
            }
        }
        menu.addItem(menuItem("Check for Updates", enabled: !model.engineChecking) { [weak app] in app?.checkEngineUpdates() })
        if let root = st.root {
            menu.addItem(menuItem("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: root)])
            })
        }
        if let url = URL(string: k.homepage) {
            menu.addItem(menuItem(k == .splish ? "Open Commits on GitHub" : "Open Release Notes") { NSWorkspace.shared.open(url) })
        }
        let logPath = AppDelegate.engineLogPath(k)
        if FileManager.default.fileExists(atPath: logPath) {
            menu.addItem(menuItem("Show Last Install Log") {
                NSWorkspace.shared.open(URL(fileURLWithPath: logPath))
            })
        }
        if st.installed {
            menu.addItem(.separator())
            let item = menuItem("Remove \(k.rawValue)…", enabled: st.managed && idle && pendingEngineRemoval?.busy != true) { [weak self] in self?.askRemoveEngine(k) }
            if !st.managed { item.toolTip = "Installed outside the panel — remove it the way it was installed" }
            menu.addItem(item)
        }
        return menu
    }

    private func askRemoveEngine(_ k: EngineKind) {
        guard pendingEngineRemoval?.busy != true else { return }
        let pending = PendingEngineRemoval(kind: k)
        pendingEngineRemoval = pending
        engSig = ""
        updateEngines()
        fitHeight()
        appDelegate?.planEngineRemoval(k) { [weak self] plan in
            guard let self, self.pendingEngineRemoval?.id == pending.id else { return }
            self.pendingEngineRemoval?.plan = plan
            self.engSig = ""
            self.updateEngines()
            self.fitHeight()
        }
    }

    /// Inline confirmation: what goes to the Trash, what's deleted, what changes, and anything that blocks it.
    private func makeEngineRemovalRow(_ st: EngineState, _ p: PendingEngineRemoval) -> NSView {
        guard let app = appDelegate else { return NSView() }
        let k = st.kind
        let job = model.engineJobs[k]
        let fmt = PanelContentView.formatBytes
        let blocker = app.engineBlocker(k, removing: true)
        let row = HoverRowView(height: 70)
        row.emphasis = .systemRed

        var lines: [String] = []
        var tip: [String] = []
        let titleText: String
        var noteColor = NSColor.secondaryLabelColor
        if let plan = p.plan {
            var head = "Remove \(k.rawValue)"
            if plan.trashBytes > 0 { head += " — \(fmt(plan.trashBytes)) to the Trash" }
            titleText = head
            var what: [String] = []
            if plan.preparedBytes > 1_000_000 { what.append("deletes \(fmt(plan.preparedBytes)) of prepared weights") }
            if plan.installs > 0 { what.append("unlinks \(plan.installs) model\(plan.installs == 1 ? "" : "s")") }
            what += plan.notes
            lines.append(what.joined(separator: " · "))
            if !plan.switched.isEmpty {
                lines.append("\(plan.switched.count == 1 ? "1 background server switches" : "\(plan.switched.count) background servers switch") to \(k == .splash ? "Splish" : "Splash")")
            }
            if !plan.broken.isEmpty {
                lines.append("\(plan.broken.count == 1 ? "1 background server stops" : "\(plan.broken.count) background servers stop") working")
            }
            tip.append("Moves to the Trash:\n" + plan.trash.map { "   " + EngineScanner.tilde($0) }.joined(separator: "\n"))
            if !plan.switched.isEmpty { tip.append("Switched: " + plan.switched.joined(separator: ", ")) }
            if !plan.broken.isEmpty { tip.append("Will fail to start: " + plan.broken.joined(separator: ", ")) }
            if k == .ollama { tip.append("/usr/local/bin/ollama will point at the removed app") }
        } else {
            titleText = "Remove \(k.rawValue)"
            lines.append("Working out what goes…")
        }
        if let err = p.error { lines = [err]; noteColor = .systemOrange }
        else if p.busy { lines = [job?.step ?? "Removing…"] }
        else if let blocker { lines = [blocker]; noteColor = .systemOrange }

        let title = uiLabel(titleText, 12, .semibold)
        title.lineBreakMode = .byTruncatingTail
        let note = uiLabel(lines.joined(separator: "\n"), 10.5, .regular, noteColor)
        note.maximumNumberOfLines = 2
        note.lineBreakMode = .byTruncatingTail
        let tipText = tip.joined(separator: "\n\n")
        title.toolTip = tipText
        note.toolTip = tipText
        let text = NSStackView(views: [title, note])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        for v in [title, note] { v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }

        let cancel = rowButton(p.error == nil ? "Cancel" : "Close", width: 54)
        cancel.isEnabled = !p.busy
        cancel.onAction = { [weak self] in
            guard let self, self.pendingEngineRemoval?.id == p.id,
                  self.pendingEngineRemoval?.busy == false else { return }
            self.pendingEngineRemoval = nil
            if let job, job.failed, self.model.engineJobs[k]?.id == job.id {
                self.model.engineJobs[k] = nil
            }
            self.engSig = ""
            self.updateEngines()
            self.fitHeight()
        }
        let remove = rowButton("Remove", width: 58)
        remove.contentTintColor = .systemRed
        remove.hasDestructiveAction = true
        remove.isEnabled = blocker == nil && p.plan != nil && !p.busy && p.error == nil
        remove.onAction = { [weak self, weak app] in
            guard let self, let app, let plan = p.plan, self.pendingEngineRemoval?.id == p.id,
                  self.pendingEngineRemoval?.busy == false, self.pendingEngineRemoval?.error == nil else { return }
            self.pendingEngineRemoval?.busy = true
            self.engSig = ""
            self.updateEngines()
            app.removeEngine(k, confirmed: plan) { [weak self] error in
                guard let self, self.pendingEngineRemoval?.id == p.id else { return }
                if let error {
                    self.pendingEngineRemoval?.busy = false
                    self.pendingEngineRemoval?.error = error
                } else {
                    self.pendingEngineRemoval = nil
                }
                self.engSig = ""
                self.updateEngines()
                self.fitHeight()
            }
        }

        let h = hstack()
        h.alignment = .centerY
        h.spacing = 6
        h.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 8)
        h.translatesAutoresizingMaskIntoConstraints = false
        h.addView(text, in: .leading)
        h.addView(cancel, in: .trailing)
        h.addView(remove, in: .trailing)
        row.addSubview(h)
        NSLayoutConstraint.activate([
            h.topAnchor.constraint(equalTo: row.topAnchor),
            h.bottomAnchor.constraint(equalTo: row.bottomAnchor),
            h.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            h.trailingAnchor.constraint(equalTo: row.trailingAnchor),
        ])
        return row
    }

    // MARK: library

    private func buildLibrary(in lib: NSStackView) {
        libDiskLabel = uiLabel("Scanning…", workspace ? 12 : 10.5, .regular, .secondaryLabelColor, mono: true)
        libDiskLabel.lineBreakMode = .byTruncatingTail
        searchOnline = NSButton(checkboxWithTitle: "Hugging Face", target: self, action: #selector(searchScopeChanged))
        searchOnline.controlSize = workspace ? .regular : .small
        searchOnline.state = UserDefaults.standard.bool(forKey: "localSearchOnly") ? .off : .on
        searchOnline.toolTip = "Include Hugging Face results when searching All. Turn off to keep searches on this Mac."
        searchOnline.setContentHuggingPriority(.required, for: .horizontal)
        libDiskLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let summary = hstack()
        summary.alignment = .centerY
        summary.addView(libDiskLabel, in: .leading)
        summary.addView(searchOnline, in: .trailing)
        addFull(summary, to: lib, after: workspace ? 12 : 4)
        libDupLabel = uiLabel("", 10.5, .regular, .systemOrange)
        libDupLabel.lineBreakMode = .byTruncatingTail
        addFull(libDupLabel, to: lib, after: 10)
        addFull(hfJobRow, to: lib, after: 8)

        libSearch = NSSearchField()
        libSearch.controlSize = .regular
        libSearch.setAccessibilityLabel("Search models")
        libSearch.placeholderString = searchOnline.state == .on ? "Search models and Hugging Face" : "Search this Mac"
        libSearch.toolTip = "Find a model (⌘F)"
        libSearch.delegate = self
        libSearch.sendsWholeSearchString = true      // the action fires on Return and on clear
        libSearch.target = self
        libSearch.action = #selector(libSearchSubmitted)
        libSearch.setContentHuggingPriority(.defaultLow, for: .horizontal)
        libFilter = NSSegmentedControl(labels: ["All", "Favorites", "Unused"], trackingMode: .selectOne,
                                       target: self, action: #selector(libFilterChanged))
        libFilter.controlSize = workspace ? .regular : .small
        libFilter.setAccessibilityLabel("Filter local models")
        libFilter.selectedSegment = 0
        libFilter.setToolTip("Favorites", forSegment: 1)
        libFilter.setToolTip("Not used for 30 days (favorites excluded)", forSegment: 2)
        libFilter.setContentHuggingPriority(.required, for: .horizontal)
        let filterRow = hstack()
        filterRow.alignment = .centerY
        filterRow.spacing = 8
        filterRow.addArrangedSubview(libSearch)
        filterRow.addArrangedSubview(libFilter)
        addFull(filterRow, to: lib, after: workspace ? 16 : 8)

        libList = NSStackView()
        libList.orientation = .vertical
        libList.alignment = .width
        libList.spacing = 4
        libList.translatesAutoresizingMaskIntoConstraints = false
        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(libList)
        libScroll = NSScrollView()
        libScroll.drawsBackground = false
        libScroll.hasVerticalScroller = false
        libScroll.borderType = .noBorder
        libScroll.documentView = doc
        let clip = libScroll.contentView
        libScrollHeight = libScroll.heightAnchor.constraint(equalToConstant: 200)
        NSLayoutConstraint.activate([
            libList.topAnchor.constraint(equalTo: doc.topAnchor),
            libList.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            libList.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            libList.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
            doc.topAnchor.constraint(equalTo: clip.topAnchor),
            doc.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            doc.widthAnchor.constraint(equalTo: clip.widthAnchor),
        ])
        libScrollHeight.isActive = !workspace
        libScroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        addFull(libScroll, to: lib, after: 4)
    }

    @objc private func searchScopeChanged() {
        if !LibraryStore.readOnly { UserDefaults.standard.set(searchOnline.state != .on, forKey: "localSearchOnly") }
        libFilterChanged()
    }

    @objc private func libFilterChanged() {
        searchOnline.isEnabled = libFilter.selectedSegment == 0
        libSearch.placeholderString = searchOnline.state == .on && searchOnline.isEnabled ? "Search models and Hugging Face" : "Search this Mac"
        searchHFFromLibrary(now: false)
        libScroll.contentView.scroll(to: .zero)
        libSig = ""
        updateLibrary()
        fitHeight()
    }

    func controlTextDidChange(_ obj: Notification) {
        guard (obj.object as? NSSearchField) === libSearch else { return }
        libScroll.contentView.scroll(to: .zero)
        updateLibrary()
        fitHeight()
        searchHFFromLibrary(now: false)
    }

    private func updateLibrary() {
        guard let app = appDelegate else { return }
        guard let snap = model.library else {
            libDiskLabel.stringValue = "Scanning models on disk…"
            libDupLabel.isHidden = true
            return
        }
        let fmt = PanelContentView.formatBytes
        libDiskLabel.stringValue = "\(snap.models.count) models · \(fmt(snap.diskBytes)) on disk · \(fmt(snap.freeBytes)) free"
        libDiskLabel.toolTip = "Counted once per file, even when several copies share it.\nScanned \(PanelContentView.ago(snap.scannedAt)) ago"
        let dupes = snap.duplicates
        libDupLabel.isHidden = snap.duplicateBytes < 1_073_741_824
        libDupLabel.stringValue = dupes.count == 1
            ? "\(dupes[0].name) is stored twice — \(fmt(dupes[0].bytes))"
            : "\(fmt(snap.duplicateBytes)) stored twice across \(dupes.count) models (marked 2×)"
        libDupLabel.toolTip = "Same weights, saved once by Ollama and once in the HF cache:\n\n" + dupes.map { d in
            "\(d.name) — \(fmt(d.bytes))\n   Ollama: \(d.ollamaNames.joined(separator: ", "))\n   \(d.advice)"
        }.joined(separator: "\n\n")

        let live = app.liveKeys()
        let query = libSearch.stringValue.trimmingCharacters(in: .whitespaces).lowercased()
        let mode = libFilter.selectedSegment
        let now = Date()
        let stats = { (m: LibraryModel) in app.store.stats(m.key) }
        let shown = snap.models.filter { m in
            if !query.isEmpty, !m.name.lowercased().contains(query), !m.key.contains(query),
               !m.instances.contains(where: { $0.ref.lowercased().contains(query) }) { return false }
            let st = stats(m)
            switch mode {
            case 1: return st?.favorite == true
            case 2:
                guard !live.contains(m.key), st?.favorite != true else { return false }
                return now.timeIntervalSince(st?.lastUsed ?? st?.firstSeen ?? now) > 30 * 86_400
            default: return true
            }
        }.sorted { a, b in
            let la = live.contains(a.key), lb = live.contains(b.key)
            if la != lb { return la }
            let ua = stats(a)?.lastUsed ?? .distantPast, ub = stats(b)?.lastUsed ?? .distantPast
            if ua != ub { return ua > ub }
            return a.sizeBytes > b.sizeBytes
        }
        let favs = mode == 0 ? shown.filter { stats($0)?.favorite == true } : []
        let rest = mode == 0 ? shown.filter { stats($0)?.favorite != true } : shown

        var sig = "\(mode)|\(query)|\(snap.scannedAt.timeIntervalSince1970)|"
        sig += "\(model.deleting)|\(model.ollamaUp)|\(model.pendingLoads.sorted())|\(model.jobs.running.map(\.id))|\(model.pendingSplashStart ?? "")|"
        sig += "\(app.preparingModel)|\(app.packageOperation?.rawValue ?? "")|\(model.enginesScannedAt?.timeIntervalSince1970 ?? 0)|"
        for kind in EngineKind.allCases { sig += "\(model.engineJobs[kind]?.failed.description ?? "-")|" }
        for m in favs + rest {
            let st = stats(m)
            sig += "\(m.key):\(st?.favorite == true):\(live.contains(m.key)):\(st?.lastUsed.map { PanelContentView.ago($0) } ?? "-"):\(st?.contextWindowTokens ?? 0);"
        }
        if let p = pendingDelete, let m = snap.models.first(where: { $0.key == p.key }) {
            let blockers = m.instances.filter { p.ids.contains($0.id) }.compactMap { app.deleteBlocker($0) }
            sig += "del:\(p.key):\(p.ids):\(p.busy):\(p.error ?? ""):\(blockers)"
        }
        // Hugging Face results for the same query, below your own models (All filter only)
        let results = model.hfResults
        if let open = hfExpanded, !results.contains(where: { $0.id == open }) { hfExpanded = nil }
        if hfExpandFirst, !model.hfSearching, let first = results.first {
            hfExpandFirst = false
            hfExpanded = first.id
            app.fetchHFDetail(first.id, format: first.format)
        }
        let showHF = mode == 0 && searchOnline.state == .on && !query.isEmpty && (model.hfSearching || (model.hfQuery.lowercased() == query && (!results.isEmpty || model.hfError != nil)))
        let have = diskIDs
        if showHF {
            sig += "|hf:\(model.hfSearching):\(model.hfError ?? ""):\(model.hfQuery):\(hfExpanded ?? ""):\(hfRecentOnly):\(have.count):"
            sig += results.map(\.id).joined(separator: ",")
        }
        guard sig != libSig else { return }
        libSig = sig

        libList.arrangedSubviews.forEach { $0.removeFromSuperview() }
        func add(_ v: NSView) {
            libList.addArrangedSubview(v)
            v.widthAnchor.constraint(equalTo: libList.widthAnchor).isActive = true
        }
        func header(_ text: String) {
            let h = hstack()
            h.edgeInsets = NSEdgeInsets(top: libList.arrangedSubviews.isEmpty ? 2 : 8, left: 2, bottom: 2, right: 0)
            let title = eyebrow(text)
            if workspace { title.font = uiFont(15, .semibold) }
            h.addArrangedSubview(title)
            add(h)
        }
        func row(_ m: LibraryModel) {
            if let p = pendingDelete, p.key == m.key { add(makeConfirmRow(m, p, snap: snap)) }
            else { add(makeLibraryRow(m, live: live.contains(m.key))) }
        }
        if shown.isEmpty {
            let title = !query.isEmpty ? "No matching models on this Mac"
                : mode == 1 ? "No favorites yet" : mode == 2 ? "No unused models" : "Your library is empty"
            let hint = !query.isEmpty ? "Try a different name or quantization."
                : mode == 1 ? "Select the star beside a model to keep it here."
                : mode == 2 ? "Models you haven’t used for 30 days appear here."
                : "Search Hugging Face above to find a model to download."
            let icon = NSImageView(image: sysSymbol(mode == 1 ? "star" : "square.stack.3d.up", fallback: "tray", size: 28) ?? NSImage())
            icon.contentTintColor = .secondaryLabelColor
            let empty = NSStackView(views: [icon, uiLabel(title, 15, .semibold), uiLabel(hint, 12, .regular, .secondaryLabelColor)])
            empty.orientation = .vertical
            empty.alignment = .centerX
            empty.spacing = 7
            empty.edgeInsets = NSEdgeInsets(top: 28, left: 0, bottom: 28, right: 0)
            add(empty)
        }
        if !favs.isEmpty {
            header("FAVORITES")
            favs.forEach(row)
            if !rest.isEmpty { header("OTHER MODELS") }
        }
        rest.forEach(row)

        if showHF {
            let h = hstack()
            h.alignment = .centerY
            h.spacing = 8
            h.edgeInsets = NSEdgeInsets(top: 10, left: 2, bottom: 2, right: 0)
            h.addArrangedSubview(eyebrow("ON HUGGING FACE"))
            let meta = model.hfSearching ? "searching…" : results.isEmpty ? "" : "\(results.count) result\(results.count == 1 ? "" : "s")"
            h.addView(uiLabel(meta, 10.5, .regular, .secondaryLabelColor, mono: true), in: .trailing)
            let recent = NSButton(checkboxWithTitle: "Last 90 days", target: self, action: #selector(hfRecentToggled(_:)))
            recent.controlSize = .small
            recent.font = uiFont(11)
            recent.state = hfRecentOnly ? .on : .off
            recent.toolTip = "Only repos created in the last 90 days"
            h.addView(recent, in: .trailing)
            add(h)
            if let err = model.hfError, !model.hfSearching {
                add(ModelRowView(ModelRow(dot: .tertiaryLabelColor, hollow: true, name: err, dimName: true)))
            }
            for r in results {
                let open = hfExpanded == r.id
                add(makeHFResultRow(r, expanded: open, have: have.contains(r.id.lowercased())))
                if open { add(hfCard) }
            }
        }

        libList.layoutSubtreeIfNeeded()
        if !workspace { libScrollHeight.constant = min(ceil(libList.fittingSize.height), 480) }
    }

    private func makeLibraryRow(_ m: LibraryModel, live: Bool) -> NSView {
        guard let app = appDelegate else { return NSView() }
        let st = app.store.stats(m.key)
        let fav = st?.favorite == true
        let row = HoverRowView(height: workspace ? 60 : 52)
        let h = hstack()
        h.alignment = .centerY
        h.spacing = 6
        h.edgeInsets = NSEdgeInsets(top: 4, left: 6, bottom: 4, right: 4)
        h.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(h)
        NSLayoutConstraint.activate([
            h.topAnchor.constraint(equalTo: row.topAnchor),
            h.bottomAnchor.constraint(equalTo: row.bottomAnchor),
            h.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            h.trailingAnchor.constraint(equalTo: row.trailingAnchor),
        ])

        let star = ClosureButton(title: "")
        star.isBordered = false
        star.bezelStyle = .inline
        star.imagePosition = .imageOnly
        star.image = sysSymbol(fav ? "star.fill" : "star", fallback: "star", size: 12, weight: .medium)
        star.contentTintColor = fav ? .systemYellow : .tertiaryLabelColor
        star.toolTip = fav ? "Remove from favorites" : "Add to favorites"
        star.setAccessibilityLabel("\(fav ? "Unfavorite" : "Favorite") \(m.name)")
        star.onAction = { [weak app] in app?.toggleFavorite(key: m.key, name: m.name) }
        star.translatesAutoresizingMaskIntoConstraints = false
        star.widthAnchor.constraint(equalToConstant: 18).isActive = true
        h.addView(star, in: .leading)

        let variant = ModelTitle(m.name)
        let name = uiLabel(variant.name, workspace ? 14 : 13, .medium)
        var tip = [m.name] + m.instances.map { "\($0.place): \($0.ref)" }
        if let st, st.loadCount > 0 || st.secondsLoaded > 0 {
            tip.append(String(format: "Loaded %d× · %.1f h in memory · peak %.1f GB", st.loadCount, st.secondsLoaded / 3600, st.peakGB))
        }
        if let used = st?.lastUsed { tip.append("Last used \(PanelContentView.ago(used)) ago") }
        else { tip.append("Not used since tracking started") }
        name.toolTip = tip.joined(separator: "\n")
        name.lineBreakMode = .byTruncatingMiddle
        name.alignment = .left
        name.maximumNumberOfLines = 1
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let sources = m.instances.map(\.place).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        let subtitle = ([variant.quant] + [sources.joined(separator: ", "), m.repo?.split(separator: "/").first.map(String.init)])
            .compactMap { $0 }.joined(separator: " · ")
        let metadata = uiLabel(subtitle, workspace ? 12 : 11, .regular, .secondaryLabelColor)
        metadata.toolTip = subtitle
        metadata.alignment = .left
        metadata.lineBreakMode = .byTruncatingTail
        metadata.maximumNumberOfLines = 1
        metadata.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let identity = NSStackView(views: [name, metadata])
        identity.orientation = .vertical
        identity.alignment = .leading
        name.widthAnchor.constraint(lessThanOrEqualTo: identity.widthAnchor).isActive = true
        metadata.widthAnchor.constraint(lessThanOrEqualTo: identity.widthAnchor).isActive = true
        identity.spacing = 2
        identity.setContentHuggingPriority(.defaultLow, for: .horizontal)
        identity.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        h.addView(identity, in: .leading)
        if let d = model.library?.duplicates.first(where: { $0.key == m.key }) {
            let twice = uiLabel("2×", 9.5, .bold, .systemOrange, mono: true)
            twice.toolTip = "Stored twice — \(PanelContentView.formatBytes(d.bytes)) extra\n\(d.advice)"
            h.addView(twice, in: .leading)
        }

        let detail = uiLabel(PanelContentView.formatBytes(m.sizeBytes), workspace ? 12 : 11, .regular, .secondaryLabelColor, mono: true)
        detail.setContentHuggingPriority(.required, for: .horizontal)
        detail.setContentCompressionResistancePriority(.required, for: .horizontal)
        h.addView(detail, in: .trailing)
        if live {
            let status = uiLabel("In Use", 11, .medium, .secondaryLabelColor)
            status.alignment = .center
            status.widthAnchor.constraint(equalToConstant: 58).isActive = true
            h.addView(status, in: .trailing)
        } else if let instance = m.instances.first(where: { canLoad($0) }) {
            let preferred = app.preferredInstance(m).flatMap { canLoad($0) ? $0 : nil } ?? instance
            let load = rowButton("Load")
            load.toolTip = "Load in \(Self.loadTitle(preferred))"
            load.setAccessibilityLabel("Load \(m.name) in \(preferred.place)")
            load.onAction = { [weak app] in app?.loadInstance(preferred) }
            h.addView(load, in: .trailing)
        } else if let choice = m.instances.lazy.compactMap({ app.additionalLoadChoices($0, name: m.name).first }).first {
            let load = rowButton("Load")
            load.toolTip = "Load in \(choice.engine)"
            load.setAccessibilityLabel("Load \(m.name) in \(choice.engine)")
            load.onAction = { [weak app] in
                do { try choice.perform() } catch { app?.report(error.localizedDescription) }
            }
            h.addView(load, in: .trailing)
        }

        let more = NSPopUpButton(frame: .zero, pullsDown: true)
        more.isBordered = false
        more.controlSize = .small
        (more.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
        more.menu = libraryMenu(m, live: live)
        more.toolTip = "Load, reveal, copy, delete"
        more.setAccessibilityLabel("Options for \(m.name)")
        more.translatesAutoresizingMaskIntoConstraints = false
        more.widthAnchor.constraint(equalToConstant: 26).isActive = true
        h.addView(more, in: .trailing)
        return row
    }

    private func menuItem(_ title: String, enabled: Bool = true, _ run: @escaping () -> Void) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: enabled ? #selector(runMenuAction(_:)) : nil, keyEquivalent: "")
        item.target = self
        item.representedObject = MenuAction(run)
        item.isEnabled = enabled
        return item
    }

    @objc private func runMenuAction(_ item: NSMenuItem) {
        (item.representedObject as? MenuAction)?.run()
    }

    private func contextWindowMenu(_ model: LibraryModel) -> NSMenuItem {
        let item = NSMenuItem(title: "Context Window", action: nil, keyEquivalent: "")
        guard let app = appDelegate else { item.isEnabled = false; return item }
        let supported = model.instances.contains { $0.backend == .ollama || $0.backend == .splash || $0.backend == .hf }
        guard supported else {
            item.title = "Context Window — MLX engine-managed"
            item.isEnabled = false
            item.toolTip = "The MLX server has no context-window launch setting. Its max-tokens option limits reply length."
            return item
        }
        let selected = app.store.stats(model.key)?.contextWindowTokens
        item.title += " — " + (selected.map { AppDelegate.formatTokens($0) } ?? "Engine default")
        let menu = NSMenu()
        menu.autoenablesItems = false
        let automatic = menuItem("Engine default") { [weak app] in app?.setContextWindow(nil, for: model) }
        automatic.state = selected == nil ? .on : .off
        menu.addItem(automatic)
        let presets = [4_096, 8_192, 16_384, 32_768, 65_536, 131_072, 262_144]
        for tokens in presets {
            let choice = menuItem(AppDelegate.formatTokens(tokens)) { [weak app] in
                app?.setContextWindow(tokens, for: model)
            }
            choice.state = selected == tokens ? .on : .off
            menu.addItem(choice)
        }
        let custom = menuItem("Custom…") { [weak self] in self?.editContextWindow(model) }
        custom.state = selected.map { presets.contains($0) ? .off : .on } ?? .off
        menu.addItem(custom)
        menu.addItem(.separator())
        let note = NSMenuItem(title: "Next panel-managed load · saved servers unchanged", action: nil, keyEquivalent: "")
        note.isEnabled = false
        menu.addItem(note)
        if model.instances.contains(where: { $0.backend == .mlx }) {
            let mlx = NSMenuItem(title: "MLX copies remain engine-managed", action: nil, keyEquivalent: "")
            mlx.isEnabled = false
            menu.addItem(mlx)
        }
        item.submenu = menu
        return item
    }

    private static func parseContextWindow(_ input: String) -> Int? {
        var number = input.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let multiplier: Int
        if number.hasSuffix("K") { multiplier = 1_024; number.removeLast() }
        else if number.hasSuffix("M") { multiplier = 1_048_576; number.removeLast() }
        else { multiplier = 1 }
        guard let value = Int(number), value > 0 else { return nil }
        let (tokens, overflow) = value.multipliedReportingOverflow(by: multiplier)
        return overflow ? nil : tokens
    }

    private func editContextWindow(_ model: LibraryModel) {
        guard let app = appDelegate else { return }
        let alert = NSAlert()
        alert.messageText = "Context window for \(model.name)"
        let explanation = "Enter tokens, for example 32768 or 32K. Applies on the next panel-managed load; saved servers stay unchanged. Larger windows use more memory and cannot extend the model's supported context."
        alert.informativeText = explanation
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        input.placeholderString = "Tokens, e.g. 32K"
        input.stringValue = app.store.stats(model.key)?.contextWindowTokens.map(String.init) ?? ""
        alert.accessoryView = input
        alert.window.initialFirstResponder = input
        while alert.runModal() == .alertFirstButtonReturn {
            guard let tokens = PanelContentView.parseContextWindow(input.stringValue) else {
                alert.informativeText = "Enter a positive whole token count, optionally ending in K or M.\n\n" + explanation
                continue
            }
            app.setContextWindow(tokens, for: model)
            break
        }
    }

    private func libraryMenu(_ m: LibraryModel, live: Bool) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let title = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        title.image = sysSymbol("ellipsis.circle", fallback: "ellipsis", size: 12)
        menu.addItem(title)
        guard let app = appDelegate else { return menu }
        let ollamaCount = m.instances.filter { $0.backend == .ollama }.count
        func label(_ i: LibraryInstance) -> String {
            PanelContentView.loadTitle(i) + (i.backend == .ollama && ollamaCount > 1 ? " — \(i.ref)" : "")
        }

        for i in m.instances {
            menu.addItem(menuItem("Load in \(label(i))", enabled: !live && canLoad(i)) { [weak app] in app?.loadInstance(i) })
            for choice in app.additionalLoadChoices(i, name: m.name) {
                menu.addItem(menuItem("Load in \(choice.engine)", enabled: !live) { [weak app] in
                    do { try choice.perform() } catch { app?.report(error.localizedDescription) }
                })
            }
        }
        if m.instances.contains(where: { $0.backend == .mlx || $0.backend == .ollama || $0.ggufPath != nil }) {
            menu.addItem(menuItem("Model Enhancements…") { [weak app] in app?.showEnhancements(modelKey: m.key) })
            if workspace {
                menu.addItem(menuItem("Open in Coding Agent…") { [weak app] in app?.showCodingAgent(modelKey: m.key) })
            }
        }
        menu.addItem(contextWindowMenu(m))
        menu.addItem(.separator())
        let fav = app.store.isFavorite(m.key)
        menu.addItem(menuItem(fav ? "Remove from Favorites" : "Add to Favorites") { [weak app] in
            app?.toggleFavorite(key: m.key, name: m.name)
        })
        if let i = app.preferredInstance(m) {
            let path: String? = {
                switch i.backend {
                case .ollama: return i.files.max { $0.value < $1.value }?.key
                case .mlx: return i.ref
                case .splash: return i.links.first
                case .hf: return i.repoDir
                }
            }()
            if let path {
                menu.addItem(menuItem("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                })
            }
            let id = i.backend == .mlx ? (i.repo ?? i.ref) : i.ref
            menu.addItem(menuItem("Copy Model ID") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(id, forType: .string)
            })
        }
        if let repo = m.repo, let url = URL(string: "https://huggingface.co/\(repo)") {
            menu.addItem(menuItem("Open on Hugging Face") { NSWorkspace.shared.open(url) })
        }
        menu.addItem(.separator())
        for i in m.instances {
            let title = "Delete from \(i.place)" + (i.backend == .ollama && ollamaCount > 1 ? " — \(i.ref)" : "") + "…"
            menu.addItem(menuItem(title) { [weak self] in self?.askDelete(m, [i]) })
        }
        if m.instances.count > 1 {
            menu.addItem(menuItem("Delete Everywhere…") { [weak self] in self?.askDelete(m, m.instances) })
        }
        return menu
    }

    private func askDelete(_ m: LibraryModel, _ targets: [LibraryInstance]) {
        guard pendingDelete?.busy != true, !model.deleting else { return }
        pendingDelete = PendingDelete(key: m.key, ids: targets.map(\.id))
        libSig = ""
        updateLibrary()
        fitHeight()
    }

    /// Inline confirmation: what goes, how much space comes back, and anything that blocks it.
    private func makeConfirmRow(_ m: LibraryModel, _ p: PendingDelete, snap: LibrarySnapshot) -> NSView {
        guard let app = appDelegate else { return NSView() }
        let targets = m.instances.filter { p.ids.contains($0.id) }
        let freed = LibraryScanner.bytesFreed(targets, in: snap)
        let blocker = targets.compactMap { app.deleteBlocker($0) }.first
        let everywhere = targets.count == m.instances.count && m.instances.count > 1

        let row = HoverRowView(height: 74)
        row.emphasis = .systemRed

        let what = everywhere ? "Delete everywhere"
            : "Delete from \(targets.first?.place ?? "?")"
        let title = uiLabel(m.name, 13, .semibold)
        title.lineBreakMode = .byTruncatingMiddle
        title.toolTip = m.name + "\n" + targets.map { "\($0.place): \($0.ref)" }.joined(separator: "\n")

        var note: String
        var noteColor = NSColor.secondaryLabelColor
        if let err = p.error { note = err; noteColor = .systemOrange }
        else if p.busy { note = "Deleting…" }
        else if let blocker { note = blocker; noteColor = .systemOrange }
        else {
            var parts: [String] = []
            if app.store.isFavorite(m.key) { parts.append("★ Favorite") }
            if freed < max(m.sizeBytes * 0.05, 1) { parts.append("Shares its files with the other copies") }
            else if everywhere { parts.append("Removes every copy listed") }
            else {
                switch targets.first?.backend {
                case .ollama: parts.append("Removes it from Ollama")
                case .splash: parts.append("Removes the Splash install and its HF cache files")
                case .hf: parts.append("Removes the GGUF from the HF cache")
                case .mlx: parts.append("Removes the model folder from the HF cache")
                case nil: break
                }
            }
            note = parts.joined(separator: " · ")
        }
        let noteLabel = uiLabel(note, 10.5, .regular, noteColor)
        noteLabel.lineBreakMode = .byTruncatingTail
        noteLabel.toolTip = note

        let scope = uiLabel("\(what) · About \(PanelContentView.formatBytes(freed))", 11, .medium)
        scope.lineBreakMode = .byTruncatingTail
        scope.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let text = NSStackView(views: [title, scope, noteLabel])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        for v in [title, noteLabel] { v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }

        let cancel = rowButton(p.error == nil ? "Cancel" : "Close", width: 54)
        cancel.isEnabled = !p.busy
        cancel.onAction = { [weak self] in
            self?.pendingDelete = nil
            self?.libSig = ""
            self?.updateLibrary()
            self?.fitHeight()
        }
        let delete = rowButton("Delete", width: 54)
        delete.contentTintColor = .systemRed
        delete.hasDestructiveAction = true
        delete.setAccessibilityLabel("\(what): \(m.name)")
        delete.isEnabled = !targets.isEmpty && blocker == nil && !p.busy && p.error == nil
        delete.onAction = { [weak self, weak app] in
            guard let self, let app, self.pendingDelete?.token == p.token, self.pendingDelete?.busy == false else { return }
            self.pendingDelete?.busy = true
            self.libSig = ""
            self.updateLibrary()
            app.deleteFromLibrary(targets, key: m.key, name: m.name) { [weak self] error in
                guard let self, self.pendingDelete?.token == p.token else { return }
                if let error {
                    self.pendingDelete?.busy = false
                    self.pendingDelete?.error = error
                } else {
                    self.pendingDelete = nil
                }
                self.libSig = ""
                self.updateLibrary()
                self.fitHeight()
            }
        }

        let h = hstack()
        h.alignment = .centerY
        h.spacing = 6
        h.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 8)
        h.translatesAutoresizingMaskIntoConstraints = false
        h.addView(text, in: .leading)
        h.addView(cancel, in: .trailing)
        h.addView(delete, in: .trailing)
        row.addSubview(h)
        NSLayoutConstraint.activate([
            h.topAnchor.constraint(equalTo: row.topAnchor),
            h.bottomAnchor.constraint(equalTo: row.bottomAnchor),
            h.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            h.trailingAnchor.constraint(equalTo: row.trailingAnchor),
        ])
        return row
    }

    private func fitHeight() {
        guard !workspace else { return }
        let available = (window?.screen ?? NSScreen.main)?.visibleFrame.height ?? 900
        // Use the available screen before clipping the dashboard's last engine.
        let limit = max(140, available - 175 - (errorStrip.isHidden ? 0 : 60))
        if let page = pages[tab] {
            page.height.constant = min(limit, ceil(tabStacks[tab.rawValue].fittingSize.height))
        } else if tab == .library {
            let controls = tabStacks[tab.rawValue].fittingSize.height - libScrollHeight.constant
            libScrollHeight.constant = min(max(100, limit - controls), 480, ceil(libList.fittingSize.height))
        }
        layoutSubtreeIfNeeded()
        let h = ceil(rootStack.fittingSize.height) + 28
        guard abs(h - fittedHeight) > 0.5 else { return }
        fittedHeight = h
        appDelegate?.contentHeightChanged(h, for: self)
    }

    // MARK: flush

    private func updateFlush() {
        let plan = appDelegate?.flushPlan()
        flushButton.isHidden = plan?.isEmpty ?? true
        flushButton.title = plan?.external.isEmpty == false ? "Free Memory…" : "Free Memory"
        guard flushConfirming, let plan else { flushSection.isHidden = true; return }
        let extent = plan.external.map(\.label).joined(separator: ", ")
        let owned = appDelegate?.runtimeHub.ownedInstances.map { $0.1 } ?? []
        let sig = "\(plan.summary)|\(extent)|\(String(format: "%.1f", plan.panelGB + plan.externalGB))|\(model.mlxServers.compactMap(\.pid))|\(model.splashServers.compactMap(\.pid))|\(owned)"
        if sig != flushSig {
            flushSig = sig
            flushRows.arrangedSubviews.forEach { $0.removeFromSuperview() }
            let row = makeFlushConfirmRow(plan)
            flushRows.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: flushRows.widthAnchor).isActive = true
        }
        flushSection.isHidden = false
    }

    private func beginFlush() {
        guard let app = appDelegate else { return }
        let plan = app.flushPlan()
        guard !plan.isEmpty else { return }
        if plan.external.isEmpty {
            app.performFlush(plan, includeExternal: false)   // everything is the panel's: just do it
        } else {
            flushConfirming = true
            rebuild()
        }
    }

    private func makeFlushConfirmRow(_ plan: FlushPlan) -> NSView {
        let row = HoverRowView(height: 56)
        row.emphasis = .systemOrange

        let title = uiLabel(String(format: "Flush — frees %.1f GB", plan.panelGB + plan.externalGB),
                            12, .semibold)
        title.lineBreakMode = .byTruncatingTail
        let extent = plan.external.map(\.label).joined(separator: ", ")
        let noteLabel = uiLabel("Also stops (not the panel's): \(extent)", 10.5, .regular, .secondaryLabelColor)
        noteLabel.lineBreakMode = .byTruncatingTail
        noteLabel.toolTip = "\(plan.summary)\nAlso stops (not the panel's): \(extent)"
        let text = NSStackView(views: [title, noteLabel])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        for v in [title, noteLabel] { v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }

        let cancel = rowButton("Cancel", width: 54)
        cancel.onAction = { [weak self] in self?.flushConfirming = false; self?.rebuild() }
        let panelOnly = rowButton("Panel only", width: 78)
        panelOnly.onAction = { [weak self] in
            guard let self, let app = self.appDelegate else { return }
            self.flushConfirming = false
            app.performFlush(plan, includeExternal: false)
            self.rebuild()
        }
        let all = rowButton("Stop all", width: 66)
        all.contentTintColor = .systemRed
        all.hasDestructiveAction = true
        all.onAction = { [weak self] in
            guard let self, let app = self.appDelegate else { return }
            self.flushConfirming = false
            app.performFlush(plan, includeExternal: true)
            self.rebuild()
        }

        let h = hstack()
        h.alignment = .centerY
        h.spacing = 6
        h.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 8)
        h.translatesAutoresizingMaskIntoConstraints = false
        h.addView(text, in: .leading)
        h.addView(cancel, in: .trailing)
        h.addView(panelOnly, in: .trailing)
        h.addView(all, in: .trailing)
        row.addSubview(h)
        NSLayoutConstraint.activate([
            h.topAnchor.constraint(equalTo: row.topAnchor),
            h.bottomAnchor.constraint(equalTo: row.bottomAnchor),
            h.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            h.trailingAnchor.constraint(equalTo: row.trailingAnchor),
        ])
        return row
    }

    // MARK: row specs

    private func placeholder(_ key: String, _ title: String, hint: String) -> RowSpec {
        RowSpec(key: key, kind: .model(ModelRow(dot: .tertiaryLabelColor, hollow: true, name: title,
                                                info: hint, dimName: true)))
    }

    private static func ejectCountdown(_ secs: Int) -> String {
        secs >= 120 ? "Ejects in \(secs / 60) min" : String(format: "Ejects in %d:%02d", secs / 60, secs % 60)
    }

    private func activeSpec(_ item: RuntimeActivity.Item, app: AppDelegate) -> RowSpec {
        let name = item.name
        let size = item.memoryGB.map { String(format: "%.1f GB", $0) } ?? ""
        let engine = RuntimeCatalog.descriptor(item.engine).name
        let location = item.local ? "" : " · Remote"
        switch item.source {
        case .ollama(let m):
            var detail = "Ollama" + location
            var ejecting = false
            if let exp = m.expiresAt {
                let secs = Int(exp.timeIntervalSinceNow)
                if secs > 0 { detail += " · " + Self.ejectCountdown(secs) } else { ejecting = true; detail += " · Ejecting…" }
            }
            let act = model.loaded.count == 1 ? AppDelegate.activity(for: m, slots: model.ollamaSlots) : nil
            var info = m.name
            if let ctx = m.contextLength { info += "\ncontext \(AppDelegate.formatTokens(ctx))" }
            if let act {
                if let t = act.total, t > 0, let c = act.contextTokens {
                    info += "\nprompt \(tok(t)) of \(AppDelegate.formatTokens(c)) context"
                }
                if let cr = act.cacheReused { info += "\nprefix cache reused \(pct(cr))" }
                if act.truncated { info += "\nprompt was truncated to fit the context" }
                if let l = act.last, l.outputTokens > 0 { info += "\nlast reply \(tok(l.outputTokens)) tokens" }
            }
            return RowSpec(key: item.key, kind: .model(ModelRow(dot: .systemGreen, pulse: ejecting, name: name,
                size: size, detail: detail, action: RowAction(title: "Eject", enabled: !ejecting && !model.pendingLoads.contains(m.name),
                    tooltip: ejecting ? "Unloading…" : "Unload from memory", run: { [weak app] in app?.unloadModel(m.name) }),
                info: info, activity: ollamaRowActivity(act))))
        case .mlx(let srv):
            var info = "\(srv.name)\nport \(srv.port)" + (srv.pid.map { "\npid \($0)" } ?? "")
            if let path = srv.modelPath { info += "\n\(path)" }
            if srv.panel { info += "\nPanel slot — picking another model replaces it" }
            return RowSpec(key: item.key, kind: .model(ModelRow(
                dot: .systemPurple, name: name, port: srv.port, size: size, detail: engine,
                action: RowAction(title: "Stop", tooltip: "Stop server",
                                  run: { [weak self] in self?.appDelegate?.stopMlx(srv) }),
                info: info, activity: mlxRowActivity(srv.activity))))
        case .splash(let srv):
            var info = [srv.displayName, "port \(srv.port)"]
            if let pid = srv.pid { info.append("pid \(pid)") }
            if let ctx = srv.contextTokens { info.append("context \(AppDelegate.formatTokens(ctx))") }
            if srv.peakGB > 0 { info.append(String(format: "peak %.1f GB", srv.peakGB)) }
            info.append(srv.label.map { "LaunchAgent \($0)" } ?? "started by hand (\(srv.engine.lowercased()) serve)")
            if srv.engine == "Splish" { info.append("engine: Splish (M5-tuned Splash fork)") }
            if let agent = srv.agentModel, srv.running, agent != srv.displayName {
                info.append("agent model: \(agent)")
            }
            if let log = srv.lastLog { info.append(log) }
            if let mt = srv.metrics {
                if let t = mt.ttftP50 { info.append(String(format: "TTFT p50 %.1fs", t / 1000)) }
                if let t = mt.ttftP95 { info.append(String(format: "TTFT p95 %.1fs", t / 1000)) }
                if let i = mt.itlP50 { info.append(String(format: "inter-token p50 %.0f ms", i)) }
                if let d = mt.draftAcceptance, d > 0 { info.append("draft acceptance \(pct(d))") }
                if let r = mt.cacheReusedTokens, r > 0 { info.append("cache reused \(tok(r)) tokens") }
                if let th = mt.thermal { info.append("thermal \(th)") }
                if let mp = mt.memoryPressure, mp != "normal" { info.append("memory pressure \(mp)") }
                if let w = mt.oldestWaitMs, w > 0 { info.append("oldest wait \(Int(w)) ms") }
                if let up = mt.uptime { info.append("up \(durText(up))") }
            }

            let detail = srv.ready ? "\(srv.engine)\(srv.busy ? " · Busy" : "")"
                                   : "\(srv.engine) · Starting…"
            return RowSpec(key: item.key, kind: .model(ModelRow(dot: srv.ready ? .systemTeal : .systemOrange, pulse: !srv.ready,
                name: name, port: srv.port, size: size, detail: detail,
                action: RowAction(title: "Stop", tooltip: "Stop server", run: { [weak app] in app?.stopSplash(srv) }),
                info: info.joined(separator: "\n"), activity: splashRowActivity(srv))))
        case .profile(let profile, let instance, let pid):
            let actions = app.runtimeHub.actions(for: profile)
            var action: RowAction?
            if let pid, actions.contains(.stop) {
                action = RowAction(title: "Stop", tooltip: "Stop \(profile.id)") { [weak app] in
                    guard let app, app.runtimeHub.pid(profile.id) == pid else { return }
                    do { try app.runtimeHub.stop(profile.id) } catch { app.report(error.localizedDescription) }
                }
            } else if let instance, actions.contains(.unload) {
                action = RowAction(title: "Unload", tooltip: "Unload \(instance)") { [weak app] in
                    do { try app?.runtimeHub.perform(.unload, model: instance, on: profile) }
                    catch { app?.report(error.localizedDescription) }
                }
            }
            let detail = [engine + location, item.detail].filter { !$0.isEmpty }.joined(separator: " · ")
            return RowSpec(key: item.key, kind: .model(ModelRow(dot: item.starting ? .systemOrange : .controlAccentColor,
                pulse: item.starting, name: name, port: item.port, size: size, detail: detail, action: action,
                info: "\(profile.id) · \(profile.endpoint)\n\(name)\n" + (app.runtimeHub.observations[profile.id]?.message ?? detail))))
        case .api(let token):
            let unload = RowAction(title: "Unload", enabled: !app.localAPI.busy, tooltip: "Unload the local API model") { [weak app] in
                do { try app?.localAPI.unload(token: token) } catch { app?.report(error.localizedDescription) }
            }
            return RowSpec(key: item.key, kind: .model(ModelRow(dot: .controlAccentColor, name: name, port: item.port,
                size: size, detail: "\(engine) · \(item.detail)", action: unload, info: "\(name)\n\(engine) · Local API")))
        }
    }

    // MARK: rows

    private func swapRows(_ stack: NSStackView, specs: [RowSpec]) {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        var prev: NSView?
        for spec in specs {
            let view: NSView
            switch spec.kind {
            case let .model(r):
                view = ModelRowView(r)
            }
            view.wantsLayer = true
            if !reduceMotion, let layer = view.layer {
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = 0.25
                fade.toValue = 1
                fade.duration = 0.2
                fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
                layer.add(fade, forKey: "fade-in")
            }
            stack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            if let prev { stack.setCustomSpacing(4, after: prev) }
            prev = view
            rowCache[spec.key] = view
        }
    }

}

#if !PANEL_TESTS
@main
struct LocalAIManager {
    @MainActor static func main() {
        if CommandLine.arguments.dropFirst().first == "--benchmark" {
            BenchmarkCommand.main(Array(CommandLine.arguments.dropFirst(2)))
        }
        if CommandLine.arguments.dropFirst().first == "--qualify" {
            Task {
                do {
                    let ok = try await RuntimeQualification.run(Array(CommandLine.arguments.dropFirst(2)))
                    exit(ok ? 0 : 1)
                } catch {
                    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                    exit(2)
                }
            }
            dispatchMain()
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(CommandLine.arguments.contains("--window") ? .regular : .accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}
#endif

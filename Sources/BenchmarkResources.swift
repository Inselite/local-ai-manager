import Darwin
import Foundation

/// System-wide observations. These include other applications, not just the server.
struct BenchmarkResources: Codable {
    let physicalBytes: UInt64
    let reclaimableEstimate: UInt64
    let swapBytes: UInt64
    let pressure: Int32
    let thermal: Int
    // Optional for reports written before the VM breakdown was recorded.
    var pages: Pages?

    struct Pages: Codable {
        let freeBytes: UInt64 // excludes speculative pages already in file-backed memory
        let fileBackedBytes: UInt64
        let purgeableBytes: UInt64
        let compressedBytes: UInt64
        let wiredBytes: UInt64

        init(_ vm: vm_statistics64, pageSize: UInt64) {
            func bytes(_ count: UInt32) -> UInt64 { UInt64(count) * pageSize }
            freeBytes = bytes(vm.free_count - min(vm.free_count, vm.speculative_count))
            fileBackedBytes = bytes(vm.external_page_count)
            // Volatile, non-wired anonymous pages only. Inactive is not a separate pool.
            purgeableBytes = bytes(min(vm.purgeable_count, vm.internal_page_count))
            compressedBytes = bytes(vm.compressor_page_count)
            wiredBytes = bytes(vm.wire_count)
        }

        func available(physical: UInt64) -> UInt64 {
            let pageable = physical - min(physical, wiredBytes)
            let ceiling = pageable - min(pageable, compressedBytes)
            return min(ceiling, freeBytes + fileBackedBytes + purgeableBytes)
        }
    }

    var reserveBytes: UInt64 { max(2 << 30, physicalBytes / 16) }
    var budgetBytes: UInt64 {
        let available = min(physicalBytes, reclaimableEstimate)
        return available - min(available, reserveBytes)
    }

    var pauseReason: String? {
        if pressure != 1 { return "Memory pressure is elevated. Wait before benchmarking." }
        if thermal >= ProcessInfo.ThermalState.serious.rawValue { return "The Mac is too warm. Wait before benchmarking." }
        return nil
    }

    static func sample() throws -> Self {
        var vm = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let status = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        var swap = xsw_usage(), swapSize = MemoryLayout<xsw_usage>.size
        var mib: [Int32] = [CTL_VM, VM_SWAPUSAGE]
        var pressure: Int32 = 0, size = MemoryLayout<Int32>.size
        guard status == KERN_SUCCESS, sysctl(&mib, 2, &swap, &swapSize, nil, 0) == 0,
              sysctlbyname("kern.memorystatus_vm_pressure_level", &pressure, &size, nil, 0) == 0 else {
            throw RuntimeError("Can’t check memory pressure and swap. Benchmark not started.")
        }
        let pages = Pages(vm, pageSize: UInt64(getpagesize()))
        let info = ProcessInfo.processInfo
        return Self(physicalBytes: info.physicalMemory, reclaimableEstimate: pages.available(physical: info.physicalMemory),
                    swapBytes: swap.xsu_used, pressure: pressure, thermal: info.thermalState.rawValue, pages: pages)
    }

    func check(estimate: UInt64? = nil, baseline: UInt64? = nil) throws {
        if let reason = pauseReason { throw RuntimeError(reason) }
        if let estimate, estimate > budgetBytes {
            throw RuntimeError("Not enough headroom: need \(estimate - budgetBytes) more bytes after the system reserve. No sessions were unloaded.")
        }
        if let baseline, swapBytes > baseline, swapBytes - baseline > 512 << 20 {
            throw RuntimeError("Swap grew by more than 512 MiB. Stopping the benchmark.")
        }
    }
}

/// Spawn a new process group so a private daemon's runners share its lifetime. The
/// group is never signalled after waitpid releases the leader's PID for reuse.
final class BenchmarkChild {
    private var pid: pid_t = 0
    private(set) var exitedSuccessfully = false

    init(binary: URL, arguments: [String], environment: [String: String], home: URL) throws {
        let argv = ([binary.path] + arguments).map { strdup($0) } + [nil]
        let env = environment.map { strdup($0.key + "=" + $0.value) } + [nil]
        defer { for s in argv + env { free(s) } }
        var attrs: posix_spawnattr_t?, io: posix_spawn_file_actions_t?
        guard posix_spawnattr_init(&attrs) == 0 else { throw RuntimeError("Cannot initialize server launch.") }
        defer { posix_spawnattr_destroy(&attrs) }
        guard posix_spawn_file_actions_init(&io) == 0 else { throw RuntimeError("Cannot isolate server I/O.") }
        defer { posix_spawn_file_actions_destroy(&io) }
        var signals = sigset_t()
        sigemptyset(&signals)
        for sig in [SIGINT, SIGTERM, SIGHUP, SIGPIPE] { sigaddset(&signals, sig) }
        let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_CLOEXEC_DEFAULT)
        guard posix_spawnattr_setflags(&attrs, flags) == 0, posix_spawnattr_setpgroup(&attrs, 0) == 0,
              posix_spawnattr_setsigdefault(&attrs, &signals) == 0,
              posix_spawn_file_actions_addchdir_np(&io, home.path) == 0,
              posix_spawn_file_actions_addopen(&io, 0, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&io, 1, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&io, 2, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawn(&pid, binary.path, &io, &attrs, argv, env) == 0 else {
            pid = 0
            throw RuntimeError("Can’t launch this server in an isolated process group.")
        }
    }

    var running: Bool {
        var status = siginfo_t()
        return pid > 0 && waitid(P_PID, id_t(pid), &status, WEXITED | WNOHANG | WNOWAIT) == 0 && status.si_pid == 0
    }

    var residentBytes: UInt64? {
        guard pid > 0 else { return nil }
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size, info.pti_resident_size > 0 else { return nil }
        return info.pti_resident_size
    }

    func stop() async {
        guard pid > 0 else { return }
        kill(-pid, SIGTERM)
        // Cancellation must not cancel teardown. Wait for a graceful exit first.
        let deadline = ContinuousClock.now + .seconds(3)
        while running && ContinuousClock.now < deadline {
            await Task.detached { try? await Task.sleep(for: .milliseconds(50)) }.value
        }
        reap()
    }

    private func reap() {
        guard pid > 0 else { return }
        kill(-pid, SIGKILL)
        var status: Int32 = 0
        var result: pid_t
        repeat { result = waitpid(pid, &status, 0) } while result == -1 && errno == EINTR
        exitedSuccessfully = result == pid && status == 0
        pid = 0
    }

    deinit { reap() }
}

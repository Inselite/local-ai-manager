import os
import Foundation

/// A checkout can change after installation while a library scan is running.
final class LockedLocation: Sendable {
    private let storage: OSAllocatedUnfairLock<String?>
    init(_ initial: String?) { storage = OSAllocatedUnfairLock(initialState: initial) }
    var path: String? {
        get { storage.withLock { $0 } }
        set { storage.withLock { $0 = newValue } }
    }
}

/// A callback may only change the generation it started. Slots serialize launches
/// on one backend, not unrelated downloads on other backends.
struct ModelJobs {
    private var slots: [HFJob.Target: HFJob] = [:]
    private var order: [HFJob.Target] = []

    var all: [HFJob] { order.compactMap { slots[$0] } }
    var running: [HFJob] { all.filter(\.isActive) }
    var displayed: HFJob? { all.first(where: \.isActive) ?? all.first }
    var busy: Bool { slots.values.contains(where: \.isActive) }

    func active(_ target: HFJob.Target) -> HFJob? {
        guard let job = slots[target], job.isActive else { return nil }
        return job
    }

    func active(id: UUID) -> HFJob? {
        slots.values.first { $0.id == id && $0.isActive }
    }

    @discardableResult
    mutating func begin(_ job: HFJob) -> Bool {
        guard active(job.target) == nil else { return false }
        order.removeAll { $0 == job.target }
        order.insert(job.target, at: 0)
        slots[job.target] = job
        return true
    }

    @discardableResult
    mutating func update(_ id: UUID, _ change: (inout HFJob) -> Void) -> Bool {
        guard let target = active(id: id)?.target else { return false }
        change(&slots[target]!)
        return true
    }

    mutating func clear(_ id: UUID) {
        guard let target = slots.values.first(where: { $0.id == id })?.target else { return }
        order.removeAll { $0 == target }
        slots[target] = nil
    }
}

extension HFJob {
    var isActive: Bool { !done && !failed }
    func conflicts(with kind: EngineKind) -> Bool {
        switch target {
        case .ollama: return kind == .ollama
        case .mlx: return kind == .mlx
        case .splash: return kind == .splash || kind == .splish
        }
    }
}

/// The timer is owned by the app, never by a window. Reopening the panel or
/// creating another observer cannot add polling loops or extra graph samples.
final class BackendClock {
    private var timer: Timer?
    private var ticks = 0

    func start(_ tick: @escaping (_ backgroundDue: Bool, _ hourly: Bool) -> Void) {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.ticks = (self.ticks + 1) % 1800
            tick(self.ticks.isMultiple(of: 2), self.ticks == 0)
        }
    }

    deinit { timer?.invalidate() }
}

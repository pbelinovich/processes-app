import Foundation
import IOKit.ps
import IOKit.pwr_mgt

// Per-task power options: keep the Mac awake while a run's process runs, and skip scheduled slots on battery.
// Power state is read only when a slot is due or a manual run is claimed; nothing here polls.

protocol TaskPowerControl: Sendable {
    /// Creates a PreventUserIdleSystemSleep assertion; nil when IOKit refuses.
    func preventIdleSleep(name: String) -> UInt32?
    func allowIdleSleep(_ assertion: UInt32)
    /// true only when the Mac currently draws from its battery (false on AC, UPS or a desktop without a battery).
    func isOnBatteryPower() -> Bool
}

struct LiveTaskPowerControl: TaskPowerControl {
    func preventIdleSleep(name: String) -> UInt32? {
        var assertion: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleSystemSleep as CFString,
                                                 IOPMAssertionLevel(kIOPMAssertionLevelOn), name as CFString, &assertion)
        return result == kIOReturnSuccess ? assertion : nil
    }

    func allowIdleSleep(_ assertion: UInt32) { IOPMAssertionRelease(assertion) }

    func isOnBatteryPower() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return false }
        return (type as String) == kIOPSBatteryPowerValue
    }
}

/// One assertion per run ID. Lock-protected so the app can release everything while quitting
/// without waiting for the transaction queue; the kernel also drops them when the process exits.
final class TaskAwakeAssertions: @unchecked Sendable {
    private let power: any TaskPowerControl
    private let lock = NSLock()
    private var held: [String: UInt32] = [:]

    init(power: any TaskPowerControl) { self.power = power }

    var runIDs: Set<String> { lock.withLock { Set(held.keys) } }

    static func name(for task: TaskDefinition) -> String { "Processes: \(task.name)" }

    /// Returns false when IOKit refused the assertion. A second call for the same run keeps the first assertion.
    @discardableResult
    func hold(runID: String, name: String) -> Bool {
        lock.withLock {
            if held[runID] != nil { return true }
            guard let assertion = power.preventIdleSleep(name: name) else { return false }
            held[runID] = assertion
            return true
        }
    }

    func release(runID: String) {
        guard let assertion = lock.withLock({ held.removeValue(forKey: runID) }) else { return }
        power.allowIdleSleep(assertion)
    }

    func releaseAll() {
        let assertions = lock.withLock { () -> [UInt32] in
            defer { held.removeAll() }
            return Array(held.values)
        }
        assertions.forEach(power.allowIdleSleep)
    }

    deinit { held.values.forEach(power.allowIdleSleep) }
}

extension RunRecord {
    static let batteryReason = "On battery power"
}

extension TaskRuntimeState {
    /// Consecutive battery skips share one record (“Skipped ×N”), like overlap skips, so a frequent
    /// task on battery does not flush real runs out of the history.
    mutating func recordBatterySkip(id: String, slot: Date, at date: Date) {
        lastDueAt = slot
        if var last = history.last, last.status == .skipped, last.summary == RunRecord.batteryReason {
            last.skippedCount = (last.skippedCount ?? 1) + 1
            last.slot = slot
            last.startedAt = date
            history[history.count - 1] = last
            return
        }
        append(RunRecord(id: id, slot: slot, trigger: .scheduled, startedAt: date, duration: 0, status: .skipped,
                         summary: RunRecord.batteryReason))
    }
}

extension TaskEngine {
    /// Reads the power source at most once per evaluation and only for a due AC-only task.
    func skipsOnBattery(_ task: TaskDefinition, cache: inout Bool?) -> Bool {
        guard task.onlyOnACPower else { return false }
        if cache == nil { cache = power.isOnBatteryPower() }
        return cache == true
    }

    /// Log notes for a manual run of an AC-only task while on battery: it runs anyway.
    func manualRunPowerNotes(_ task: TaskDefinition) -> [String] {
        guard task.onlyOnACPower, power.isOnBatteryPower() else { return [] }
        return ["on battery power; a manual run ignores “Only on AC power”"]
    }

    /// Called once the process runs (after resume, or when a survivor is adopted after a restart).
    func keepAwakeIfNeeded(_ task: TaskDefinition, runID: String) {
        // A refused assertion does not stop the run; IOKit practically never refuses one.
        guard task.keepAwake else { return }
        awake.hold(runID: runID, name: TaskAwakeAssertions.name(for: task))
    }
}

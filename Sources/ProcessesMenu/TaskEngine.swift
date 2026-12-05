import Foundation
import Network

/// File locks and filesystem syscalls can block an OS thread. Keep that work off
/// both AppKit and the cooperative executor on a dedicated serial dispatch queue.
final class TaskWorkExecutor: Sendable {
    let queue = DispatchQueue(label: "local.processes.tasks", qos: .utility)

    func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
    }
}

protocol NetworkWaiter: Sendable {
    /// true as soon as a usable network path exists, false after `timeout`.
    func waitForNetwork(timeout: TimeInterval) async -> Bool
}

/// Local path check only; the app itself makes no network requests.
struct LiveNetworkWaiter: NetworkWaiter {
    func waitForNetwork(timeout: TimeInterval) async -> Bool {
        guard !Task.isCancelled else { return false }
        let monitor = NWPathMonitor()
        let (results, result) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(1))
        monitor.pathUpdateHandler = { path in
            if path.status == .satisfied {
                result.yield(true)
                result.finish()
            }
        }
        monitor.start(queue: .global(qos: .utility))
        let expiry = Task {
            do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
            result.yield(false)
            result.finish()
        }
        defer { expiry.cancel(); monitor.cancel(); result.finish() }
        var iterator = results.makeAsyncIterator()
        return await iterator.next() ?? false
    }
}

/// The serial queue owns mutable scheduler state and durable transactions.
/// Launch preparation, network waits and exit watchers post replies with their captured run ID.
final class TaskEngine: @unchecked Sendable {
    let executor = TaskWorkExecutor()
    let launchQueue = DispatchQueue(label: "local.processes.tasks.prepare", qos: .utility, attributes: .concurrent)
    let launchLimit = 4
    let store: TaskStore
    let launcher: any TaskLauncher
    let network: any NetworkWaiter
    let power: any TaskPowerControl
    let secrets: any TaskSecretStore
    /// Keep-awake assertions of running runs, keyed by run ID.
    let awake: TaskAwakeAssertions
    let now: @Sendable () -> Date
    let calendar: @Sendable () -> Calendar
    let networkTimeout: TimeInterval = 60
    let saveState: @Sendable (TaskStore, TaskStateFile) throws -> Void
    let editLockTimeout: Duration = .seconds(2)
    var publish: (@Sendable (TaskSchedulerSnapshot) -> Void)?
    var revision = 0
    var timerRevision = 0
    var schedulerLock: Int32?

    var config = TaskConfig() {
        didSet { taskProblems = Self.problems(in: config) }
    }
    var taskProblems: [String: [String]] = [:]
    var state = TaskStateFile()
    var configError: (message: String, backup: String?)?
    var warning: String?
    var stateReadFailed = false
    var stateRecovery: TaskStore.StateRecovery = .none
    var stateActivated = false
    /// Runs the last state activation closed as Interrupted because the previous app instance stopped during them.
    var recoveredRunIDs: Set<String> = []
    var nextWake: Date?
    var running: [String: any RunningTask] = [:]
    var pending: [String: PendingLaunch] = [:]
    var ready: [ReadyLaunch] = []
    var launchPumpScheduled = false
    /// Run IDs holding one of the `launchLimit` preparation workers. Taken in `startPreparation`,
    /// returned only by `releaseSlot`, even after the task's pending entry is gone.
    var preparationSlots: Set<String> = []
    var prepared: [PreparedLaunch] = []
    var completions: [Completion] = []
    /// Running runs the person asked to stop: whatever their outcome (a non-zero exit can race the signal), they earn no retry.
    var stopRequests: Set<String> = []
    var started = false
    var configWatcher: DispatchSourceFileSystemObject?
    var configStamp: TaskStore.ConfigStamp?

    init(store: TaskStore, launcher: any TaskLauncher, network: any NetworkWaiter,
         now: @escaping @Sendable () -> Date, calendar: @escaping @Sendable () -> Calendar,
         saveState: @escaping @Sendable (TaskStore, TaskStateFile) throws -> Void,
         power: any TaskPowerControl = LiveTaskPowerControl(), secrets: any TaskSecretStore = LiveKeychainSecrets()) {
        self.store = store
        self.power = power
        self.secrets = secrets
        awake = TaskAwakeAssertions(power: power)
        self.launcher = launcher
        self.network = network
        self.now = now
        self.calendar = calendar
        self.saveState = saveState
    }

    deinit {
        configWatcher?.cancel()
        for launch in pending.values {
            launch.cancellation.cancel()
            launch.networkWait?.cancel()
        }
        if let schedulerLock { close(schedulerLock) }
    }

    func submit<T: Sendable>(_ work: @escaping @Sendable (TaskEngine) -> T) async -> T {
        await executor.run { work(self) }
    }

    func enqueue(_ work: @escaping @Sendable (TaskEngine) -> Void) {
        executor.queue.async { work(self) }
    }

    func acquireOwnership() throws -> String? {
        if schedulerLock == nil { schedulerLock = try store.acquireSchedulerLock() }
        guard schedulerLock != nil else { return nil }
        return store.notificationScope
    }

    var snapshot: TaskSchedulerSnapshot {
        dispatchPrecondition(condition: .onQueue(executor.queue))
        return TaskSchedulerSnapshot(revision: revision, timerRevision: timerRevision, config: config, state: state, configError: configError,
                                     warning: warning, nextWake: nextWake, running: running, pending: Set(pending.keys),
                                     waitingForNetwork: waitingForNetwork, taskProblems: taskProblems,
                                     recoveredRunIDs: recoveredRunIDs)
    }

    static func problems(in config: TaskConfig) -> [String: [String]] {
        var result: [String: [String]] = [:]
        for task in config.tasks {
            let problems = task.configurationProblems
            if !problems.isEmpty { result[task.id] = problems }
        }
        return result
    }

    var hasLaunchWork: Bool { !preparationSlots.isEmpty }

    var waitingForNetwork: Set<String> {
        Set(pending.compactMap { id, launch in
            if case .waitingForNetwork = launch.phase { return id }
            return nil
        })
    }
}

// MARK: Lifecycle

extension TaskEngine {
    func start(watchingConfig: Bool, publish: @escaping @Sendable (TaskSchedulerSnapshot) -> Void) -> TaskSchedulerSnapshot {
        guard !started else { return snapshot }
        self.publish = publish
        started = true
        if watchingConfig {
            configWatcher = store.watchConfigDirectory(on: executor.queue) { [weak self] in
                guard let self, self.store.configStamp != self.configStamp else { return }
                self.reloadFromDisk()
            }
        }
        configStamp = store.configStamp
        switch store.loadConfig() {
        case .loaded(let loaded): config = loaded
        case .missing: config = TaskConfig()
        case .broken(let message, let backup):
            configError = (message, backup)
            config = TaskConfig()
        }
        loadState()
        if configError == nil && !stateReadFailed { activateLoadedState() } else { notify() }
        return snapshot
    }

    func stopWatchingConfig() {
        configWatcher?.cancel()
        configWatcher = nil
    }
}

// MARK: Scheduling

extension TaskEngine {
    /// Starts due runs, records skipped slots and arms the timer for the next one. Cheap; call on any wake-up.
    func evaluate(retryState: Bool = false, stateChanged: Bool = false) {
        if retryState, stateReadFailed, configError == nil {
            reloadFromDisk()
            return
        }
        timerRevision += 1
        guard started, configError == nil, !stateReadFailed else {
            if stateChanged { persist() }
            nextWake = nil
            notify()
            return
        }
        let date = now()
        let calendar = calendar()
        var dirty = stateChanged
        var claims: [ReadyLaunch] = []
        var onBattery: Bool?
        for task in config.tasks {
            guard var taskState = state.tasks[task.id] else { continue }
            // Completion accounts for overlaps through the leader's exit time.
            if running[task.id]?.endedAt != nil { continue }
            // A clock moved far back must not silence the task for days.
            let future = date.addingTimeInterval(86_400)
            if taskState.anchor > future || (taskState.lastDueAt ?? .distantPast) > future {
                taskState.anchor = min(taskState.anchor, wholeSecond(date))
                if taskState.lastDueAt != nil { taskState.lastDueAt = date }
                state.tasks[task.id] = taskState
                dirty = true
            }
            if let retry = taskState.pendingRetry, retry.at > future {
                taskState.pendingRetry?.at = wholeSecond(date)
                state.tasks[task.id] = taskState
                dirty = true
            }
            switch ScheduleRules.decide(task, state: taskState, now: date, calendar: calendar) {
            case .none:
                // An AC-only task drops a retry that falls due on battery, as it skips a slot.
                if retryIsDue(task, at: date), skipsOnBattery(task, cache: &onBattery) {
                    taskState.pendingRetry = nil
                    state.tasks[task.id] = taskState
                    dirty = true
                } else if let claim = claimDueRetry(task, at: date) {
                    claims.append(claim)
                    dirty = true
                }
            case .skip(let slot, let reason):
                recordSkip(in: &taskState, slot: slot, at: date, reason: reason)
                // A regular slot that comes due supersedes a pending retry, even when it is skipped.
                taskState.pendingRetry = nil
                state.tasks[task.id] = taskState
                dirty = true
            case .run(let slot, _) where skipsOnBattery(task, cache: &onBattery):
                taskState.recordBatterySkip(id: shortID(), slot: slot, at: date)
                taskState.pendingRetry = nil
                state.tasks[task.id] = taskState
                dirty = true
            case .run(let slot, let catchUp):
                if let claim = claim(task, slot: slot, trigger: catchUp ? .catchUp : .scheduled) {
                    claims.append(claim)
                    dirty = true
                }
            }
        }
        if dirty { commitClaims(claims) }
        // One timer for the nearest event: a schedule slot or a pending retry.
        let wake = config.tasks.flatMap { task in
            [state.tasks[task.id].flatMap { ScheduleRules.nextRun(task, state: $0, now: date, calendar: calendar) }, retryWake(task)]
                .compactMap { $0 }
        }.filter { $0 > date }.min()
        nextWake = wake
        notify()
    }

    func recordSkip(in taskState: inout TaskRuntimeState, slot: Date, at date: Date, reason: String) {
        taskState.recordSkip(id: shortID(), slot: slot, at: date, reason: reason, overlap: taskState.current != nil)
    }
}

// MARK: Actions

extension TaskEngine {
    typealias EditError = TaskEditError

    enum RunExpectation: Sendable {
        case current
        case generation(UUID?)
        case preview(TaskRunPreview)
    }

    enum Action: Sendable {
        case add(TaskDefinition)
        case update(TaskDefinition, TaskDefinition)
        case enable(TaskDefinition, Bool)
        case delete(TaskDefinition)
        case run(String, RunExpectation)
        case stop(TaskDefinition, String?)
        case reset(String?)

        var key: String? {
            switch self {
            case .add(let task), .update(let task, _), .enable(let task, _), .delete(let task), .stop(let task, _): task.id
            case .run(let id, _): id
            case .reset: nil
            }
        }
    }

    func perform(_ action: Action) -> (TaskSchedulerSnapshot, Result<Void, any Error>) {
        let result = Result {
            switch action {
            case .add(let task): try add(task)
            case .update(let task, let original): try update(task, original: original)
            case .enable(let task, let enabled): try setEnabled(task, enabled)
            case .delete(let task): try delete(task)
            case .run(let id, let expected): try runNow(id, expected: expected)
            case .stop(let task, let runID): try stop(task, runID: runID)
            case .reset(let backup): try resetBrokenConfig(backup: backup)
            }
        }
        return (snapshot, result)
    }

    func add(_ task: TaskDefinition) throws {
        guard configError == nil else { throw EditError.configBroken }
        let errors = task.validationErrors
        guard errors.isEmpty else { throw EditError.invalid(errors) }
        apply(try store.modify(now: now, lockTimeout: editLockTimeout) { config in
            guard !config.tasks.contains(where: { $0.id == task.id }) else { throw EditError.duplicateID }
            config.tasks.append(task)
        })
    }

    func update(_ task: TaskDefinition, original: TaskDefinition) throws {
        guard configError == nil else { throw EditError.configBroken }
        let errors = task.validationErrors
        guard errors.isEmpty else { throw EditError.invalid(errors) }
        apply(try store.modify(now: now, lockTimeout: editLockTimeout) { config in
            guard let index = config.tasks.firstIndex(where: { $0.id == task.id }) else { throw EditError.unknownTask }
            let latest = config.tasks[index]
            guard latest.creationID == original.creationID else { throw EditError.staleTask }
            let updated = task.applyingEditorChanges(since: original, to: latest)
            let competingEdits = !task.hasSameExecutionInputs(as: original) && !latest.hasSameExecutionInputs(as: original) &&
                !latest.hasSameExecutionInputs(as: task)
            guard updated.hasSameExecutionContext(as: task), !competingEdits else {
                throw EditError.commandConflict(latest)
            }
            let mergedErrors = updated.validationErrors(checkWorkingDirectory: false)
            guard mergedErrors.isEmpty else { throw EditError.invalid(mergedErrors) }
            config.tasks[index] = updated
        })
    }

    /// Disabling lets a run in progress finish; use stop() to end it.
    func setEnabled(_ task: TaskDefinition, _ enabled: Bool) throws {
        guard configError == nil else { throw EditError.configBroken }
        apply(try store.modify(now: now, lockTimeout: editLockTimeout) { config in
            guard let index = config.tasks.firstIndex(where: { $0.id == task.id }) else { throw EditError.unknownTask }
            guard config.tasks[index].creationID == task.creationID else { throw EditError.staleTask }
            config.tasks[index].enabled = enabled
        })
    }

    func delete(_ task: TaskDefinition) throws {
        guard configError == nil else { throw EditError.configBroken }
        apply(try store.modify(lockTimeout: editLockTimeout) { config in
            guard let index = config.tasks.firstIndex(where: { $0.id == task.id }) else { throw EditError.unknownTask }
            guard config.tasks[index].creationID == task.creationID else { throw EditError.staleTask }
            config.tasks.remove(at: index)
        })
    }


    func runNow(_ id: String, expected: RunExpectation) throws {
        reloadFromDisk()
        guard configError == nil else { throw EditError.configBroken }
        guard stateActivated, !stateReadFailed else { throw EditError.unavailable }
        guard let task = config.tasks.first(where: { $0.id == id }) else { throw EditError.unknownTask }
        if let problems = taskProblems[id] { throw EditError.invalid(problems) }
        var runPreview: TaskRunPreview?
        switch expected {
        case .current: break
        case .generation(let creationID):
            guard task.creationID == creationID else { throw EditError.staleTask }
        case .preview(let preview):
            guard task.creationID == preview.task.creationID else { throw EditError.staleTask }
            guard preview.matchesExecutionInputs(of: task) else { throw EditError.runPreviewChanged }
            runPreview = preview
        }
        guard state.tasks[id]?.current == nil, pending[id] == nil, running[id] == nil else { throw EditError.runAlreadyActive }
        guard let claim = claim(task, slot: nil, trigger: .manual, runPreview: runPreview) else { throw EditError.unavailable }
        pending[id]?.notes = manualRunPowerNotes(task)
        commitClaims([claim])
        notify()
    }

    func stop(_ task: TaskDefinition, runID: String?) throws {
        let id = task.id
        guard let current = config.tasks.first(where: { $0.id == id }) else { throw EditError.unknownTask }
        guard current.creationID == task.creationID else { throw EditError.staleTask }
        guard let runID, state.tasks[id]?.current?.runID == runID else { throw EditError.runChanged }
        if let handle = running[id] {
            stopRequests.insert(runID)
            handle.stop()
            return
        }
        if pending[id] != nil {
            cancelPending(id, reason: "Stopped before the run started.")
            persist()
            notify()
        }
    }

    func cancelPending(_ id: String, reason: String) {
        clearPending(id)
        guard var taskState = state.tasks[id] else { return }
        let date = now()
        guard taskState.finishCurrent({ $0.record(.stopped, startedAt: date, summary: reason, logPath: nil) }) else { return }
        state.tasks[id] = taskState
    }

    /// Starts over after a damaged tasks.json; the damaged file was already copied aside.
    func resetBrokenConfig(backup: String?) throws {
        do { try store.resetBrokenConfig(backup: backup, lockTimeout: editLockTimeout) }
        catch { reloadFromDisk(); throw error }
        configError = nil
        apply(TaskConfig())
    }
}

// MARK: Helpers

extension TaskEngine {
    @discardableResult
    func persist() -> Bool {
        guard !stateReadFailed else { return false }
        do {
            try saveState(store, state)
            return true
        } catch {
            warning = "Could not save task state: \(error.localizedDescription)"
            return false
        }
    }

    func notify() {
        revision += 1
        publish?(snapshot)
    }
    func shortID() -> String { String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).lowercased() }
    func wholeSecond(_ date: Date) -> Date { Date(timeIntervalSince1970: floor(date.timeIntervalSince1970)) }
}

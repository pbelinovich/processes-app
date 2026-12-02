import Foundation
import Network

/// File locks and filesystem syscalls can block an OS thread. Keep that work off
/// both AppKit and the cooperative executor on a dedicated serial dispatch queue.
private final class TaskWorkExecutor: Sendable {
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
        final class Once: @unchecked Sendable {
            let lock = NSLock()
            var done = false
            func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
        }
        return await withCheckedContinuation { continuation in
            let monitor = NWPathMonitor()
            let once = Once()
            let finish: @Sendable (Bool) -> Void = { value in
                guard once.claim() else { return }
                monitor.cancel()
                continuation.resume(returning: value)
            }
            monitor.pathUpdateHandler = { path in if path.status == .satisfied { finish(true) } }
            monitor.start(queue: .global(qos: .utility))
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { finish(false) }
        }
    }
}

enum TaskDisplayStatus: Equatable {
    case disabled
    case waiting
    case waitingForNetwork
    case running(since: Date)
    case finished(RunRecord)
}

/// AppKit only sees snapshots published by the transaction queue. Their revision keeps
/// asynchronous watcher notifications from overwriting a later interactive result.
private struct TaskSchedulerSnapshot: Sendable {
    var revision = 0
    var timerRevision = 0
    var config = TaskConfig()
    var state = TaskStateFile()
    var configError: (message: String, backup: String?)?
    var warning: String?
    var nextWake: Date?
    var running: [String: any RunningTask] = [:]
    var pending: Set<String> = []
    var waitingForNetwork: Set<String> = []
}

@MainActor
final class TaskScheduler {
    typealias EditError = TaskEditError
    let store: TaskStore
    var armTimer: ((Date?) -> Void)?
    var onChange: (() -> Void)?

    private let engine: TaskEngine
    private let now: @Sendable () -> Date
    private let calendar: @Sendable () -> Calendar
    private var snapshot = TaskSchedulerSnapshot()
    private var actionsInFlight: Set<String?> = []
    var config: TaskConfig { snapshot.config }
    var state: TaskStateFile { snapshot.state }
    var configError: (message: String, backup: String?)? { snapshot.configError }
    var warning: String? { snapshot.warning }
    var nextWake: Date? { snapshot.nextWake }

    init(store: TaskStore, launcher: any TaskLauncher = LiveTaskLauncher(), network: any NetworkWaiter = LiveNetworkWaiter(),
         now: @escaping @Sendable () -> Date = { Date() }, calendar: @escaping @Sendable () -> Calendar = { Calendar.current }) {
        self.store = store
        self.now = now
        self.calendar = calendar
        engine = TaskEngine(store: store, launcher: launcher, network: network, now: now, calendar: calendar)
    }

    /// Called before the app installs its status item. nil means another scheduler owns the store.
    func acquireOwnership() async throws -> String? {
        try await engine.submit { worker in Result { try worker.acquireOwnership() } }.get()
    }

    func start(watchingConfig: Bool = false) async {
        let publish: @Sendable (TaskSchedulerSnapshot) -> Void = { [weak self] snapshot in
            Task { @MainActor [weak self] in self?.apply(snapshot) }
        }
        apply(await engine.submit { $0.start(watchingConfig: watchingConfig, publish: publish) })
    }

    func stopWatchingConfig() {
        engine.enqueue { $0.stopWatchingConfig() }
    }

    func reloadFromDisk() async {
        apply(await engine.submit { worker in
            worker.reloadFromDisk()
            return worker.snapshot
        })
    }

    func evaluate(retryState: Bool = false) async {
        apply(await engine.submit { worker in
            worker.evaluate(retryState: retryState)
            return worker.snapshot
        })
    }

    func add(_ task: TaskDefinition) async throws { try await perform(.add(task)) }
    func update(_ task: TaskDefinition, original: TaskDefinition) async throws { try await perform(.update(task, original)) }
    func setEnabled(_ task: TaskDefinition, _ enabled: Bool) async throws { try await perform(.enable(task, enabled)) }
    func delete(_ task: TaskDefinition) async throws { try await perform(.delete(task)) }
    func resetBrokenConfig(backup: String?) async throws { try await perform(.reset(backup)) }
    func runNow(_ id: String) async throws { try await perform(.run(id, nil)) }
    func runNow(_ task: TaskDefinition) async throws { try await perform(.run(task.id, task)) }
    func stop(_ task: TaskDefinition, runID: String?) async throws { try await perform(.stop(task, runID)) }

    func stop(_ id: String) async throws {
        guard let task = tasks.first(where: { $0.id == id }) else { throw EditError.unknownTask }
        try await stop(task, runID: runtime(id)?.current?.runID)
    }

    private func perform(_ action: TaskEngine.Action) async throws {
        let key = action.key
        guard !actionsInFlight.contains(nil), (key != nil || actionsInFlight.isEmpty),
              actionsInFlight.insert(key).inserted else { throw EditError.actionInFlight }
        defer { actionsInFlight.remove(key) }
        let (snapshot, result) = await engine.submit { $0.perform(action) }
        apply(snapshot)
        try result.get()
    }

    private func apply(_ snapshot: TaskSchedulerSnapshot) {
        guard snapshot.revision > self.snapshot.revision else { return }
        let rearm = snapshot.timerRevision != self.snapshot.timerRevision
        self.snapshot = snapshot
        if rearm { armTimer?(snapshot.nextWake) }
        onChange?()
    }

    var tasks: [TaskDefinition] { config.tasks }
    func runtime(_ id: String) -> TaskRuntimeState? { state.tasks[id] }
    func isActive(_ id: String) -> Bool { snapshot.running[id] != nil || snapshot.pending.contains(id) }
    func tail(_ id: String, lines: Int = 8) -> [String]? { snapshot.running[id]?.tail(lines) }

    func nextRun(_ id: String) -> Date? {
        guard let task = config.tasks.first(where: { $0.id == id }), let taskState = state.tasks[id] else { return nil }
        return ScheduleRules.nextRun(task, state: taskState, now: now(), calendar: calendar())
    }

    func status(_ id: String) -> TaskDisplayStatus {
        guard let task = config.tasks.first(where: { $0.id == id }) else { return .disabled }
        if snapshot.waitingForNetwork.contains(id) { return .waitingForNetwork }
        if let current = state.tasks[id]?.current, isActive(id) { return .running(since: current.startedAt ?? current.claimedAt) }
        if !task.enabled { return .disabled }
        return state.tasks[id]?.history.last.map(TaskDisplayStatus.finished) ?? .waiting
    }

    var failedTaskNames: [String] {
        config.tasks.filter { task in
            task.enabled && state.tasks[task.id]?.lastAttempt.map { $0.status.isFailure } == true
        }.map(\.name)
    }

    /// For checks: waits for pending launches and runs and applies the final committed snapshot.
    func waitUntilIdle() async {
        while true {
            let current = await engine.submit { $0.snapshot }
            apply(current)
            if current.pending.isEmpty && current.running.isEmpty { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}

/// All mutable engine state and its I/O are confined to the private serial queue.
/// Async network and process waits post replies to that queue with their captured run ID.
private final class TaskEngine: @unchecked Sendable {
    private let executor = TaskWorkExecutor()
    private let store: TaskStore
    private let launcher: any TaskLauncher
    private let network: any NetworkWaiter
    private let now: @Sendable () -> Date
    private let calendar: @Sendable () -> Calendar
    private let networkTimeout: TimeInterval = 60
    private let editLockTimeout: Duration = .seconds(2)
    private var publish: (@Sendable (TaskSchedulerSnapshot) -> Void)?
    private var revision = 0
    private var timerRevision = 0
    private var schedulerLock: Int32?

    private var config = TaskConfig()
    private var state = TaskStateFile()
    private var configError: (message: String, backup: String?)?
    private var warning: String?
    private var stateReadFailed = false
    private var stateRecovery: TaskStore.StateRecovery = .none
    private var stateActivated = false
    private var nextWake: Date?
    private var running: [String: any RunningTask] = [:]
    private var pending: [String: Task<Void, Never>] = [:]
    private var waitingForNetwork: Set<String> = []
    private var started = false
    private var configWatcher: DispatchSourceFileSystemObject?
    private var configStamp: TaskStore.ConfigStamp?

    init(store: TaskStore, launcher: any TaskLauncher, network: any NetworkWaiter,
         now: @escaping @Sendable () -> Date, calendar: @escaping @Sendable () -> Calendar) {
        self.store = store
        self.launcher = launcher
        self.network = network
        self.now = now
        self.calendar = calendar
    }

    deinit {
        configWatcher?.cancel()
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
                                     waitingForNetwork: waitingForNetwork)
    }

    // MARK: Lifecycle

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

    private func loadState() {
        do {
            let loaded = try store.loadState(now: now())
            state = loaded.file
            warning = loaded.warning
            stateRecovery = loaded.recovery
            stateReadFailed = false
        } catch {
            warning = error.localizedDescription
            stateReadFailed = true
        }
    }

    private func activateLoadedState() {
        stateActivated = true
        let ids = Set(config.tasks.map(\.id))
        // A CLI remove/re-add may have committed just before the previous app stopped.
        let definitions = Dictionary(uniqueKeysWithValues: config.tasks.map { ($0.id, $0) })
        for (id, runtime) in state.tasks where !stateRecovery.needsSafeAnchor(id) {
            if let task = definitions[id], task.creationID == runtime.creationID { continue }
            store.removeLogs(id, creationID: runtime.creationID)
        }
        let legacyIDs = Set(config.tasks.filter { $0.creationID == nil }.map(\.id))
        store.migrateLogs(for: legacyIDs, otherIDs: ids, state: &state)
        let anchor = wholeSecond(now())
        for task in config.tasks {
            let needsSafeAnchor = stateRecovery.needsSafeAnchor(task.id)
            if state.tasks[task.id] == nil || state.tasks[task.id]?.creationID != task.creationID {
                state.tasks[task.id] = TaskRuntimeState(for: task, fallbackAnchor: anchor, useRevisionDate: !needsSafeAnchor)
            } else {
                store.migrateGenerationLogs(for: task, state: &state)
                if needsSafeAnchor {
                    state.tasks[task.id]?.anchor = anchor
                    state.tasks[task.id]?.scheduleRevisionID = task.scheduleRevision?.id
                } else {
                    state.tasks[task.id]?.applyScheduleRevision(of: task)
                }
            }
        }
        stateRecovery = .none
        for id in state.tasks.keys where !ids.contains(id) { state.tasks[id] = nil }
        recover()
        persist()
        evaluate()
    }

    /// Watches verified survivors and accounts for ambiguous claims without signalling a process or replaying a slot.
    private func recover() {
        for task in config.tasks {
            guard var taskState = state.tasks[task.id], let current = taskState.current else { continue }
            let logURL = current.logPath.map { URL(fileURLWithPath: $0) }
            let startedAt = current.startedAt ?? current.claimedAt
            if let pid = current.pid, let seconds = current.pidStartSeconds, let micro = current.pidStartMicroseconds {
                let remaining = Double(task.timeoutMinutes) * 60 - now().timeIntervalSince(startedAt)
                if let handle = launcher.adopt(pid: pid, seconds: seconds, microseconds: micro, timeout: max(0, remaining),
                                               logURL: logURL, marker: LaunchRequest.marker(taskID: task.id, runID: current.runID)) {
                    running[task.id] = handle
                    watch(task.id, runID: current.runID, handle: handle)
                    continue
                }
            }
            taskState.append(RunRecord(id: current.runID, slot: current.slot, trigger: current.trigger, startedAt: startedAt,
                                       duration: 0, status: .interrupted,
                                       summary: "The app stopped during this run; its outcome is unknown.", logPath: current.logPath))
            taskState.current = nil
            state.tasks[task.id] = taskState
        }
    }

    // MARK: Scheduling

    /// Starts due runs, records skipped slots and arms the timer for the next one. Cheap; call on any wake-up.
    func evaluate(retryState: Bool = false) {
        if retryState, stateReadFailed, configError == nil {
            reloadFromDisk()
            return
        }
        timerRevision += 1
        guard started, configError == nil, !stateReadFailed else { nextWake = nil; notify(); return }
        let date = now()
        let calendar = calendar()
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
                persist()
            }
            switch ScheduleRules.decide(task, state: taskState, now: date, calendar: calendar) {
            case .none: break
            case .skip(let slot, let reason):
                recordSkip(in: &taskState, slot: slot, at: date, reason: reason)
                state.tasks[task.id] = taskState
                persist()
            case .run(let slot, let catchUp):
                begin(task, slot: slot, trigger: catchUp ? .catchUp : .scheduled)
            }
        }
        let wake = config.tasks.compactMap { task in
            state.tasks[task.id].flatMap { ScheduleRules.nextRun(task, state: $0, now: date, calendar: calendar) }
        }.filter { $0 > date }.min()
        nextWake = wake
        notify()
    }

    private func recordSkip(in taskState: inout TaskRuntimeState, slot: Date, at date: Date, reason: String) {
        taskState.lastDueAt = slot
        taskState.append(RunRecord(id: shortID(), slot: slot, trigger: .scheduled, startedAt: date, duration: 0,
                                   status: .skipped, summary: reason))
    }

    private func begin(_ task: TaskDefinition, slot: Date?, trigger: RunTrigger) {
        guard var taskState = state.tasks[task.id], taskState.current == nil, pending[task.id] == nil else { return }
        let runID = shortID()
        taskState.current = CurrentRun(runID: runID, slot: slot, trigger: trigger, claimedAt: now())
        if let slot { taskState.lastDueAt = slot }
        state.tasks[task.id] = taskState
        guard persist() else {
            recordLaunchFailure(task.id, in: taskState, at: now(), message: warning ?? "Could not save the run claim.")
            notify()
            return
        }
        pending[task.id] = Task { [weak self, network, networkTimeout] in
            let requiresNetwork: Bool? = await self?.submit { worker in
                guard let latest = worker.reconcilePending(task.id, runID: runID) else { return nil }
                if latest.needsNetwork {
                    worker.waitingForNetwork.insert(task.id)
                    worker.notify()
                }
                return latest.needsNetwork
            }
            guard let requiresNetwork else { return }
            let online = requiresNetwork ? await network.waitForNetwork(timeout: networkTimeout) : true
            self?.enqueue { $0.launchPending(task.id, runID: runID, waited: requiresNetwork, online: online) }
        }
        notify()
    }

    private func reconcilePending(_ id: String, runID: String) -> TaskDefinition? {
        guard state.tasks[id]?.current?.runID == runID else { return nil }
        reloadFromDisk()
        guard configError == nil, state.tasks[id]?.current?.runID == runID else { return nil }
        return config.tasks.first { $0.id == id }
    }

    private func launchPending(_ id: String, runID: String, waited: Bool, online: Bool) {
        guard let latest = reconcilePending(id, runID: runID) else { return }
        if latest.needsNetwork && !waited {
            // A config change may have landed between preflight and this queue turn.
            waitingForNetwork.insert(id)
            notify()
            pending[id] = Task { [weak self, network, networkTimeout] in
                let online = await network.waitForNetwork(timeout: networkTimeout)
                self?.enqueue { $0.launchPending(id, runID: runID, waited: true, online: online) }
            }
            return
        }
        waitingForNetwork.remove(id)
        pending[id] = nil
        let notes = latest.needsNetwork && !online ? ["no network after \(Int(networkTimeout)) s; starting anyway"] : []
        launch(id, runID: runID, notes: notes)
    }

    private func launch(_ id: String, runID: String, notes: [String]) {
        guard configError == nil, let task = config.tasks.first(where: { $0.id == id }), let taskState = state.tasks[id],
              taskState.current?.runID == runID else { return }
        let startedAt = now()
        let logURL = store.runLogURL(taskID: id, creationID: task.creationID, runID: runID, startedAt: startedAt)
        var request = LaunchRequest(taskID: id, runID: runID, name: task.name, argv: task.argv(),
                                    workingDirectory: task.expandedWorkingDirectory,
                                    environment: LaunchRequest.environment(for: task, runID: runID),
                                    timeout: Double(task.timeoutMinutes) * 60, logURL: logURL)
        request.notes = notes
        do {
            let handle = try launcher.launch(request)
            var launched = taskState
            launched.lastStartedAt = startedAt
            launched.current?.startedAt = startedAt
            launched.current?.pid = handle.pid
            launched.current?.pidStartSeconds = handle.pidStartSeconds
            launched.current?.pidStartMicroseconds = handle.pidStartMicroseconds
            launched.current?.logPath = logURL.path
            state.tasks[id] = launched
            guard persist() else {
                handle.abortBeforeResume()
                throw LaunchFailure(message: warning ?? "Could not save the process identity.")
            }
            running[id] = handle
            handle.resume() // only now, with the PID saved, may the command run
            store.pruneLogs(id, creationID: task.creationID, keep: [logURL.path])
            watch(id, runID: runID, handle: handle)
        } catch {
            let exists = FileManager.default.fileExists(atPath: logURL.path)
            recordLaunchFailure(id, in: taskState, at: startedAt, message: error.localizedDescription,
                                logPath: exists ? logURL.path : nil)
            store.pruneLogs(id, creationID: task.creationID)
        }
        notify()
    }

    private func recordLaunchFailure(_ id: String, in snapshot: TaskRuntimeState, at date: Date, message: String, logPath: String? = nil) {
        guard let current = snapshot.current else { return }
        var taskState = snapshot
        taskState.current = nil
        taskState.append(RunRecord(id: current.runID, slot: current.slot, trigger: current.trigger, startedAt: date, duration: 0,
                                   status: .launchFailed, summary: message, logPath: logPath))
        state.tasks[id] = taskState
        persist()
    }

    private func watch(_ id: String, runID: String, handle: any RunningTask) {
        Task { [weak self] in
            let outcome = await handle.waitForExit()
            self?.enqueue { $0.complete(id, runID: runID, handle: handle, outcome: outcome) }
        }
    }

    private func complete(_ id: String, runID: String, handle: any RunningTask, outcome: RunOutcome) {
        guard running[id] === handle, var taskState = state.tasks[id],
              let current = taskState.current, current.runID == runID else { return }
        running[id] = nil
        let startedAt = current.startedAt ?? current.claimedAt
        let endedAt = outcome.endedAt ?? now()
        if configError == nil, let task = config.tasks.first(where: { $0.id == id }),
           case .skip(let slot, let reason) = ScheduleRules.decide(task, state: taskState, now: endedAt, calendar: calendar()) {
            recordSkip(in: &taskState, slot: slot, at: endedAt, reason: reason)
        }
        taskState.append(RunRecord(id: current.runID, slot: current.slot, trigger: current.trigger, startedAt: startedAt,
                                   duration: min(RunRecord.maxDuration, max(0, endedAt.timeIntervalSince(startedAt))), status: outcome.status,
                                   exitCode: outcome.exitCode, signal: outcome.signal, summary: outcome.summary,
                                   logPath: current.logPath))
        taskState.current = nil
        state.tasks[id] = taskState
        persist()
        evaluate()
    }

    // MARK: Actions

    private typealias EditError = TaskEditError

    enum Action: Sendable {
        case add(TaskDefinition)
        case update(TaskDefinition, TaskDefinition)
        case enable(TaskDefinition, Bool)
        case delete(TaskDefinition)
        case run(String, TaskDefinition?)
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

    private func add(_ task: TaskDefinition) throws {
        guard configError == nil else { throw EditError.configBroken }
        let errors = task.validationErrors
        guard errors.isEmpty else { throw EditError.invalid(errors) }
        apply(try store.modify(now: now, lockTimeout: editLockTimeout) { config in
            guard !config.tasks.contains(where: { $0.id == task.id }) else { throw EditError.duplicateID }
            config.tasks.append(task)
        })
    }

    private func update(_ task: TaskDefinition, original: TaskDefinition) throws {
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
    private func setEnabled(_ task: TaskDefinition, _ enabled: Bool) throws {
        guard configError == nil else { throw EditError.configBroken }
        apply(try store.modify(now: now, lockTimeout: editLockTimeout) { config in
            guard let index = config.tasks.firstIndex(where: { $0.id == task.id }) else { throw EditError.unknownTask }
            guard config.tasks[index].creationID == task.creationID else { throw EditError.staleTask }
            config.tasks[index].enabled = enabled
        })
    }

    private func delete(_ task: TaskDefinition) throws {
        guard configError == nil else { throw EditError.configBroken }
        apply(try store.modify(lockTimeout: editLockTimeout) { config in
            guard let index = config.tasks.firstIndex(where: { $0.id == task.id }) else { throw EditError.unknownTask }
            guard config.tasks[index].creationID == task.creationID else { throw EditError.staleTask }
            config.tasks.remove(at: index)
        })
    }

    /// Re-reads tasks.json after a notification or a directory event. Identical definitions
    /// need no timer changes or runtime writes, including events produced by this scheduler.
    func reloadFromDisk() {
        guard started else { return }
        // Take the stamp before reading. If a writer replaces the file during this read,
        // its queued event can still detect that newer replacement.
        configStamp = store.configStamp
        let loaded: TaskConfig
        switch store.loadConfig() {
        case .loaded(let snapshot): loaded = snapshot
        case .missing: loaded = TaskConfig()
        case .broken(let message, let backup):
            if configError?.message != message || configError?.backup != backup {
                suspendForBrokenConfig(message: message, backup: backup)
            }
            return
        }
        guard loaded != config || configError != nil || stateReadFailed else { return }
        configError = nil
        apply(loaded)
    }

    private func suspendForBrokenConfig(message: String, backup: String?) {
        configError = (message, backup)
        nextWake = nil
        timerRevision += 1
        for id in Array(pending.keys) {
            cancelPending(id, reason: "tasks.json became unreadable before the run started.")
        }
        notify()
    }

    /// Brings runtime state in line with a new set of definitions.
    private func apply(_ updated: TaskConfig) {
        if !stateActivated {
            config = updated
            if stateReadFailed { loadState() }
            if stateReadFailed { notify() } else { activateLoadedState() }
            return
        }
        let old = config
        let ids = Set(updated.tasks.map(\.id))
        let legacyIDs = Set((updated.tasks + old.tasks.filter { !ids.contains($0.id) })
            .filter { $0.creationID == nil }.map(\.id))
        store.migrateLogs(for: legacyIDs, otherIDs: ids.union(old.tasks.map(\.id)), state: &state)
        config = updated
        let anchor = wholeSecond(now())
        for task in updated.tasks {
            let previous = old.tasks.first { $0.id == task.id }
            guard var runtime = state.tasks[task.id], runtime.creationID == task.creationID else {
                detachRun(task.id)
                if let previous, previous.creationID != task.creationID {
                    store.removeLogs(previous.id, creationID: previous.creationID)
                }
                state.tasks[task.id] = TaskRuntimeState(for: task, fallbackAnchor: anchor)
                continue
            }
            // Legacy definitions edited on disk may lack a revision.
            if !runtime.applyScheduleRevision(of: task), let previous,
               previous.schedule != task.schedule || (!previous.enabled && task.enabled) {
                runtime.anchor = anchor
                runtime.lastDueAt = nil
            }
            state.tasks[task.id] = runtime
            guard pending[task.id] != nil, let current = runtime.current, current.trigger != .manual else { continue }
            if !task.enabled {
                cancelPending(task.id, reason: "Disabled before it started.")
            } else if previous?.scheduleRevision?.id != task.scheduleRevision?.id || previous?.schedule != task.schedule {
                cancelPending(task.id, reason: "The schedule changed before the run started.")
            }
        }
        for removed in old.tasks where !ids.contains(removed.id) {
            detachRun(removed.id)
            state.tasks[removed.id] = nil
            store.removeLogs(removed.id, creationID: removed.creationID)
        }
        persist()
        evaluate()
    }

    private func detachRun(_ id: String) {
        pending[id]?.cancel()
        pending[id] = nil
        waitingForNetwork.remove(id)
        running.removeValue(forKey: id)?.stop()
    }

    private func runNow(_ id: String, expected: TaskDefinition?) throws {
        reloadFromDisk()
        guard configError == nil else { throw EditError.configBroken }
        guard stateActivated, !stateReadFailed else { throw EditError.unavailable }
        guard let task = config.tasks.first(where: { $0.id == id }) else { throw EditError.unknownTask }
        if let expected, task.creationID != expected.creationID { throw EditError.staleTask }
        guard state.tasks[id]?.current == nil, pending[id] == nil else { throw EditError.runAlreadyActive }
        begin(task, slot: nil, trigger: .manual)
    }

    private func stop(_ task: TaskDefinition, runID: String?) throws {
        let id = task.id
        guard let current = config.tasks.first(where: { $0.id == id }) else { throw EditError.unknownTask }
        guard current.creationID == task.creationID else { throw EditError.staleTask }
        guard let runID, state.tasks[id]?.current?.runID == runID else { throw EditError.runChanged }
        if let handle = running[id] { handle.stop(); return }
        if pending[id] != nil { cancelPending(id, reason: "Stopped before the run started.") }
    }

    private func cancelPending(_ id: String, reason: String) {
        pending[id]?.cancel()
        pending[id] = nil
        waitingForNetwork.remove(id)
        guard var taskState = state.tasks[id], let current = taskState.current else { return }
        taskState.append(RunRecord(id: current.runID, slot: current.slot, trigger: current.trigger, startedAt: now(),
                                   duration: 0, status: .stopped, summary: reason))
        taskState.current = nil
        state.tasks[id] = taskState
        persist()
        notify()
    }

    /// Starts over after a damaged tasks.json; the damaged file was already copied aside.
    private func resetBrokenConfig(backup: String?) throws {
        do { try store.resetBrokenConfig(backup: backup, lockTimeout: editLockTimeout) }
        catch { reloadFromDisk(); throw error }
        configError = nil
        apply(TaskConfig())
    }

    // MARK: Helpers

    @discardableResult
    private func persist() -> Bool {
        guard !stateReadFailed else { return false }
        do {
            try store.save(state)
            return true
        } catch {
            warning = "Could not save task state: \(error.localizedDescription)"
            return false
        }
    }

    private func notify() {
        revision += 1
        publish?(snapshot)
    }
    private func shortID() -> String { String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).lowercased() }
    private func wholeSecond(_ date: Date) -> Date { Date(timeIntervalSince1970: floor(date.timeIntervalSince1970)) }
}

enum TaskEditError: LocalizedError {
    case configBroken, invalid([String]), unknownTask, staleTask, duplicateID, actionInFlight, runAlreadyActive, runChanged, unavailable
    case commandConflict(TaskDefinition)
    var errorDescription: String? {
        switch self {
        case .configBroken: "tasks.json is damaged; reset it before editing."
        case .invalid(let errors): errors.joined(separator: "\n")
        case .unknownTask: "This task no longer exists."
        case .staleTask: "This task was replaced. Review the current task and try again."
        case .actionInFlight: "Another action for this task is in progress."
        case .runAlreadyActive: "This task already has a run in progress."
        case .runChanged: "The selected run has already finished or changed."
        case .unavailable: "The scheduler is waiting for the task state to become available."
        case .duplicateID: "A task with this id already exists."
        case .commandConflict: "The command changed while the editor was open (argv, PATH, or working folder). Review the refreshed form, reapply your edits, and save again."
        }
    }
}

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

enum TaskDisplayStatus: Equatable {
    case disabled
    case waiting
    case waitingForNetwork
    case running(since: Date)
    case finished(RunRecord)
}

/// The execution inputs and resolved argv from the row whose Run button was clicked.
struct TaskRunPreview: Equatable, Sendable {
    let task: TaskDefinition
    let argv: [String]

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.task == rhs.task && lhs.argv.hasSameUTF8(as: rhs.argv)
    }

    func matchesExecutionInputs(of definition: TaskDefinition) -> Bool {
        definition.id.hasSameUTF8(as: task.id) && definition.hasSameExecutionInputs(as: task) &&
            definition.environment.hasSameUTF8(as: task.environment)
    }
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
    /// Loaded definitions that fail validation: shown, never scheduled or started.
    var taskProblems: [String: [String]] = [:]
}

@MainActor
final class TaskScheduler {
    typealias EditError = TaskEditError
    var armTimer: ((Date?) -> Void)?
    var onChange: (() -> Void)?

    private let engine: TaskEngine
    private let logPreviews: TaskLogPreviewReader
    private let now: @Sendable () -> Date
    private let calendar: @Sendable () -> Calendar
    private var snapshot = TaskSchedulerSnapshot()
    private var actionsInFlight: Set<String?> = []
    var config: TaskConfig { snapshot.config }
    var state: TaskStateFile { snapshot.state }
    var configError: (message: String, backup: String?)? { snapshot.configError }
    /// State warnings plus one line per loaded task that cannot run.
    var warning: String? {
        let problems = config.tasks.compactMap { task -> String? in
            guard let errors = snapshot.taskProblems[task.id], !errors.isEmpty else { return nil }
            return "Task “\(task.name)” will not run until it is fixed: " + errors.joined(separator: " ")
        }
        let lines = [snapshot.warning].compactMap { $0 } + problems
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }
    /// Validation problems of a loaded definition (empty when the task can run).
    func problems(_ id: String) -> [String] { snapshot.taskProblems[id] ?? [] }
    var nextWake: Date? { snapshot.nextWake }

    init(store: TaskStore, launcher: any TaskLauncher = LiveTaskLauncher(), network: any NetworkWaiter = LiveNetworkWaiter(),
         now: @escaping @Sendable () -> Date = { Date() }, calendar: @escaping @Sendable () -> Calendar = { Calendar.current },
         saveState: @escaping @Sendable (TaskStore, TaskStateFile) throws -> Void = { try $0.save($1) },
         readLogPreview: @escaping @Sendable (TaskStore, String, Int?) -> TaskStore.LogPreview = {
             $0.previewLog(at: $1, lines: $2)
         }) {
        self.now = now
        self.calendar = calendar
        engine = TaskEngine(store: store, launcher: launcher, network: network, now: now, calendar: calendar, saveState: saveState)
        logPreviews = TaskLogPreviewReader(store: store, read: readLogPreview)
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

    func previewLog(at path: String, lines: Int?) async -> TaskStore.LogPreview? {
        await logPreviews.preview(at: path, lines: lines)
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
    func runNow(_ id: String) async throws { try await perform(.run(id, .current)) }
    func runNow(_ preview: TaskRunPreview) async throws { try await perform(.run(preview.task.id, .preview(preview))) }

    /// A delivered CLI request waits its turn on the transaction queue. In-flight UI
    /// actions can proceed, and the engine rechecks the generation and run state at entry.
    func runFromCLI(_ request: TaskCLI.RunRequest) async throws {
        try await submitAction(.run(request.id, .generation(request.creationID)))
    }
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
        try await submitAction(action)
    }

    private func submitAction(_ action: TaskEngine.Action) async throws {
        // Enqueue before yielding the main actor so a later notification cannot overtake an edit.
        let (snapshot, result): (TaskSchedulerSnapshot, Result<Void, any Error>) = await withCheckedContinuation { continuation in
            engine.enqueue { worker in continuation.resume(returning: worker.perform(action)) }
        }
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
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while true {
            let (current, preparing) = await engine.submit { ($0.snapshot, $0.hasLaunchWork) }
            apply(current)
            if current.pending.isEmpty && current.running.isEmpty && !preparing { return }
            precondition(ContinuousClock.now < deadline, "Timed out waiting for the task scheduler to become idle")
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}

private final class TaskWorkCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
}

/// One potentially blocking read at a time. A newer selection replaces the waiting
/// request and discards the active result without waiting for its syscall to return.
@MainActor
private final class TaskLogPreviewReader {
    private struct Request {
        let id: UUID
        let path: String
        let lines: Int?
        let cancellation: TaskWorkCancellation
        var reply: CheckedContinuation<TaskStore.LogPreview?, Never>?

        mutating func cancel() {
            cancellation.cancel()
            reply?.resume(returning: nil)
            reply = nil
        }
    }

    private let queue = DispatchQueue(label: "local.processes.tasks.preview", qos: .utility)
    private let store: TaskStore
    private let read: @Sendable (TaskStore, String, Int?) -> TaskStore.LogPreview
    private var active: Request?
    private var latest: Request?

    init(store: TaskStore, read: @escaping @Sendable (TaskStore, String, Int?) -> TaskStore.LogPreview) {
        self.store = store
        self.read = read
    }

    func preview(at path: String, lines: Int?) async -> TaskStore.LogPreview? {
        let id = UUID()
        let cancellation = TaskWorkCancellation()
        let result: TaskStore.LogPreview? = await withTaskCancellationHandler {
            await withCheckedContinuation { reply in
                guard !cancellation.isCancelled else { reply.resume(returning: nil); return }
                let request = Request(id: id, path: path, lines: lines, cancellation: cancellation, reply: reply)
                if active == nil {
                    start(request)
                } else {
                    active?.cancel()
                    latest?.cancel()
                    latest = request
                }
            }
        } onCancel: {
            cancellation.cancel()
            Task { @MainActor [weak self] in self?.cancel(id) }
        }
        return cancellation.isCancelled ? nil : result
    }

    private func start(_ request: Request) {
        active = request
        let (id, path, lines, cancellation) = (request.id, request.path, request.lines, request.cancellation)
        queue.async { [weak self, store, read] in
            let result = cancellation.isCancelled ? nil : read(store, path, lines)
            Task { @MainActor [weak self] in self?.finish(id, result: result) }
        }
    }

    private func cancel(_ id: UUID) {
        if active?.id == id { active?.cancel() }
        if latest?.id == id {
            latest?.cancel()
            latest = nil
        }
    }

    private func finish(_ id: UUID, result: TaskStore.LogPreview?) {
        guard let request = active, request.id == id else { return }
        request.reply?.resume(returning: request.cancellation.isCancelled ? nil : result)
        active = nil
        if let waiting = latest {
            latest = nil
            start(waiting)
        }
    }
}

/// The serial queue owns mutable scheduler state and durable transactions.
/// Launch preparation, network waits and exit watchers post replies with their captured run ID.
private final class TaskEngine: @unchecked Sendable {
    private let executor = TaskWorkExecutor()
    private let launchQueue = DispatchQueue(label: "local.processes.tasks.prepare", qos: .utility, attributes: .concurrent)
    private let launchLimit = 4
    private let store: TaskStore
    private let launcher: any TaskLauncher
    private let network: any NetworkWaiter
    private let now: @Sendable () -> Date
    private let calendar: @Sendable () -> Calendar
    private let networkTimeout: TimeInterval = 60
    private let saveState: @Sendable (TaskStore, TaskStateFile) throws -> Void
    private let editLockTimeout: Duration = .seconds(2)
    private var publish: (@Sendable (TaskSchedulerSnapshot) -> Void)?
    private var revision = 0
    private var timerRevision = 0
    private var schedulerLock: Int32?

    private var config = TaskConfig() {
        didSet { taskProblems = Self.problems(in: config) }
    }
    private var taskProblems: [String: [String]] = [:]
    private var state = TaskStateFile()
    private var configError: (message: String, backup: String?)?
    private var warning: String?
    private var stateReadFailed = false
    private var stateRecovery: TaskStore.StateRecovery = .none
    private var stateActivated = false
    private var nextWake: Date?
    private var running: [String: any RunningTask] = [:]
    private var pending: [String: PendingLaunch] = [:]
    private var ready: [ReadyLaunch] = []
    private var launchPumpScheduled = false
    /// Run IDs holding one of the `launchLimit` preparation workers. Taken in `startPreparation`,
    /// returned only by `releaseSlot`, even after the task's pending entry is gone.
    private var preparationSlots: Set<String> = []
    private var prepared: [PreparedLaunch] = []
    private var completions: [Completion] = []
    private var started = false
    private var configWatcher: DispatchSourceFileSystemObject?
    private var configStamp: TaskStore.ConfigStamp?

    init(store: TaskStore, launcher: any TaskLauncher, network: any NetworkWaiter,
         now: @escaping @Sendable () -> Date, calendar: @escaping @Sendable () -> Calendar,
         saveState: @escaping @Sendable (TaskStore, TaskStateFile) throws -> Void) {
        self.store = store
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
                                     waitingForNetwork: waitingForNetwork, taskProblems: taskProblems)
    }

    private static func problems(in config: TaskConfig) -> [String: [String]] {
        var result: [String: [String]] = [:]
        for task in config.tasks {
            let problems = task.configurationProblems
            if !problems.isEmpty { result[task.id] = problems }
        }
        return result
    }

    var hasLaunchWork: Bool { !preparationSlots.isEmpty }

    private var waitingForNetwork: Set<String> {
        Set(pending.compactMap { id, launch in
            if case .waitingForNetwork = launch.phase { return id }
            return nil
        })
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
        evaluate(stateChanged: true)
    }

    /// Watches verified survivors and accounts for ambiguous claims without signalling a process or replaying a slot.
    private func recover() {
        for task in config.tasks {
            guard var taskState = state.tasks[task.id], let current = taskState.current else { continue }
            let logURL = current.logPath.map { URL(fileURLWithPath: $0) }
            if let pid = current.pid, let seconds = current.pidStartSeconds, let micro = current.pidStartMicroseconds {
                let observedAt = now()
                // A crash after resume but before the start write leaves a durable PID only.
                // A verified survivor can use this observation time without charging it for suspension.
                let startedAt = current.startedAt ?? observedAt
                // An invalid loaded timeout must neither kill the survivor at once nor let it run unbounded.
                let timeoutMinutes = current.launchTimeoutMinutes ?? min(max(task.timeoutMinutes, 1), 24 * 60)
                let remaining = Double(timeoutMinutes) * 60 - max(0, observedAt.timeIntervalSince(startedAt))
                if let handle = launcher.adopt(pid: pid, seconds: seconds, microseconds: micro, timeout: max(0, remaining),
                                               logURL: logURL, marker: LaunchRequest.marker(taskID: task.id, runID: current.runID)) {
                    if current.startedAt == nil {
                        taskState.lastStartedAt = startedAt
                        taskState.current?.startedAt = startedAt
                    }
                    taskState.current?.launchTimeoutMinutes = timeoutMinutes
                    state.tasks[task.id] = taskState
                    running[task.id] = handle
                    watch(task.id, runID: current.runID, handle: handle)
                    continue
                }
            }
            taskState.finishCurrent {
                $0.record(.interrupted, startedAt: $0.startedAt ?? $0.claimedAt,
                          summary: "The app stopped during this run; its outcome is unknown.", logPath: $0.logPath)
            }
            state.tasks[task.id] = taskState
        }
    }

    // MARK: Scheduling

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
            switch ScheduleRules.decide(task, state: taskState, now: date, calendar: calendar) {
            case .none: break
            case .skip(let slot, let reason):
                recordSkip(in: &taskState, slot: slot, at: date, reason: reason)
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
        let wake = config.tasks.compactMap { task in
            state.tasks[task.id].flatMap { ScheduleRules.nextRun(task, state: $0, now: date, calendar: calendar) }
        }.filter { $0 > date }.min()
        nextWake = wake
        notify()
    }

    private func recordSkip(in taskState: inout TaskRuntimeState, slot: Date, at date: Date, reason: String) {
        taskState.recordSkip(id: shortID(), slot: slot, at: date, reason: reason, overlap: taskState.current != nil)
    }

    /// Where a claimed run is between its durable claim and `running`. Exactly one phase per pending task.
    private enum LaunchPhase: Equatable {
        /// Queued in `ready` for the launch pump.
        case claimed
        /// A network probe identified by its wait ID is outstanding.
        case waitingForNetwork(UUID)
        /// Holds a preparation slot; the suspended child may exist on a worker thread.
        case preparing
        /// The PID is durable; resume waits for the config lock.
        case staged
    }

    private struct PendingLaunch {
        let runPreview: TaskRunPreview?
        let cancellation = TaskWorkCancellation()
        var phase = LaunchPhase.claimed
        var networkWait: Task<Void, Never>?
    }

    private struct ReadyLaunch: Sendable {
        let id: String
        let runID: String
        var networkAvailable: Bool?
    }

    private struct PreparedLaunch: Sendable {
        let ready: ReadyLaunch
        let task: TaskDefinition
        let preparedAt: Date
        let logURL: URL
        let failureLogPath: String?
        let result: Result<any RunningTask, any Error>
    }

    private struct StagedLaunch: Sendable {
        let item: PreparedLaunch
        let handle: any RunningTask
    }

    private func claim(_ task: TaskDefinition, slot: Date?, trigger: RunTrigger, runPreview: TaskRunPreview? = nil) -> ReadyLaunch? {
        guard var taskState = state.tasks[task.id], taskState.current == nil, pending[task.id] == nil else { return nil }
        let runID = shortID()
        taskState.current = CurrentRun(runID: runID, slot: slot, trigger: trigger, claimedAt: now())
        if let slot { taskState.lastDueAt = slot }
        state.tasks[task.id] = taskState
        pending[task.id] = PendingLaunch(runPreview: runPreview)
        return ReadyLaunch(id: task.id, runID: runID)
    }

    /// Persist every consumed slot in the batch before any launch enters preparation.
    private func commitClaims(_ claims: [ReadyLaunch]) {
        if persist() {
            queueLaunches(claims)
        } else if !claims.isEmpty {
            let message = warning ?? "Could not save the run claim."
            for claim in claims {
                clearPending(claim.id)
                if let runtime = state.tasks[claim.id] {
                    recordLaunchFailure(claim.id, in: runtime, at: now(), message: message)
                }
            }
            persist()
        }
    }

    private func queueLaunches(_ launches: [ReadyLaunch]) {
        guard !launches.isEmpty else { return }
        ready.append(contentsOf: launches)
        scheduleLaunchPump()
    }

    private func scheduleLaunchPump() {
        // Classify new claims even when every preparation slot is occupied.
        guard !launchPumpScheduled, !ready.isEmpty else { return }
        launchPumpScheduled = true
        enqueue { $0.prepareLaunches() }
    }

    private func isPending(_ launch: ReadyLaunch) -> Bool {
        pending[launch.id] != nil && state.tasks[launch.id]?.current?.runID == launch.runID
    }

    private func prepareLaunches() {
        launchPumpScheduled = false
        reloadFromDisk()
        guard configError == nil else { return }
        let batch = ready
        ready = []
        let tasks = Dictionary(uniqueKeysWithValues: config.tasks.map { ($0.id, $0) })
        var changedNetworkStatus = false
        for launch in batch where isPending(launch) {
            guard let task = tasks[launch.id] else { continue }
            if let problems = taskProblems[launch.id], let runtime = state.tasks[launch.id] {
                // The definition changed on disk to one that fails validation before the run started.
                clearPending(launch.id)
                recordLaunchFailure(launch.id, in: runtime, at: now(), message: problems.joined(separator: " "))
                persist()
                changedNetworkStatus = true
                continue
            }
            if task.needsNetwork, launch.networkAvailable == nil {
                if case .waitingForNetwork = pending[launch.id]?.phase {} else {
                    startNetworkWait(launch)
                    changedNetworkStatus = true
                }
            } else if preparationSlots.count < launchLimit, let cancellation = pending[launch.id]?.cancellation {
                cancelNetworkWait(launch.id)
                startPreparation(launch, task: task, cancellation: cancellation)
            } else {
                ready.append(launch)
            }
        }
        if changedNetworkStatus { notify() }
    }

    private func startNetworkWait(_ launch: ReadyLaunch) {
        let waitID = UUID()
        pending[launch.id]?.phase = .waitingForNetwork(waitID)
        pending[launch.id]?.networkWait = Task { [weak self, network, networkTimeout] in
            let online = await network.waitForNetwork(timeout: networkTimeout)
            guard !Task.isCancelled else { return }
            self?.enqueue { worker in
                guard worker.isPending(launch), worker.pending[launch.id]?.phase == .waitingForNetwork(waitID) else { return }
                worker.pending[launch.id]?.networkWait = nil
                worker.pending[launch.id]?.phase = .claimed
                worker.queueLaunches([ReadyLaunch(id: launch.id, runID: launch.runID, networkAvailable: online)])
                worker.notify()
            }
        }
    }

    private func cancelNetworkWait(_ id: String) {
        pending[id]?.networkWait?.cancel()
        pending[id]?.networkWait = nil
        if case .waitingForNetwork = pending[id]?.phase { pending[id]?.phase = .claimed }
    }

    private func startPreparation(_ launch: ReadyLaunch, task: TaskDefinition, cancellation: TaskWorkCancellation) {
        precondition(preparationSlots.count < launchLimit && preparationSlots.insert(launch.runID).inserted,
                     "a run holds at most one preparation slot")
        pending[launch.id]?.phase = .preparing
        let approvedArgv = pending[launch.id]?.runPreview?.argv
        launchQueue.async { [weak self, store, launcher, now, networkTimeout] in
            let item = Self.prepareLaunch(launch, task: task, approvedArgv: approvedArgv, cancellation: cancellation, store: store,
                                          launcher: launcher, now: now, networkTimeout: networkTimeout)
            if let self {
                self.enqueue { $0.receivePreparation(item, for: launch) }
            } else if let item {
                Self.discard(item, keepLog: false)
            }
        }
    }

    private static func prepareLaunch(_ launch: ReadyLaunch, task: TaskDefinition, approvedArgv: [String]?,
                                      cancellation: TaskWorkCancellation, store: TaskStore,
                                      launcher: any TaskLauncher, now: @Sendable () -> Date,
                                      networkTimeout: TimeInterval) -> PreparedLaunch? {
        guard !cancellation.isCancelled else { return nil }
        let preparedAt = now()
        let logURL = store.runLogURL(taskID: task.id, creationID: task.creationID, runID: launch.runID, startedAt: preparedAt)
        // PATH resolution may have changed on disk since the click. For that run use the argv actually shown.
        var request = LaunchRequest(taskID: task.id, runID: launch.runID, name: task.name, argv: approvedArgv ?? task.argv(),
                                    workingDirectory: task.expandedWorkingDirectory,
                                    environment: LaunchRequest.environment(for: task, runID: launch.runID),
                                    timeout: Double(task.timeoutMinutes) * 60, logURL: logURL)
        if task.needsNetwork, launch.networkAvailable == false {
            request.notes = ["no network after \(Int(networkTimeout)) s; starting anyway"]
        }
        guard !cancellation.isCancelled else { return nil }
        let result = Result { try launcher.launch(request) }
        let failureLogPath: String?
        if case .failure = result, FileManager.default.fileExists(atPath: logURL.path) { failureLogPath = logURL.path }
        else { failureLogPath = nil }
        return PreparedLaunch(ready: launch, task: task, preparedAt: preparedAt, logURL: logURL,
                              failureLogPath: failureLogPath, result: result)
    }

    private func receivePreparation(_ item: PreparedLaunch?, for launch: ReadyLaunch) {
        guard let item else { releaseSlot(launch.runID); return }
        let needsFlush = prepared.isEmpty
        prepared.append(item)
        if needsFlush {
            // Batch only results that are already arriving. Never wait for a still-blocked probe.
            executor.queue.asyncAfter(deadline: .now() + .milliseconds(5)) { [self] in
                let batch = prepared
                prepared = []
                commitPreparedLaunches(batch)
            }
        }
    }

    /// The only place a preparation slot is returned.
    private func releaseSlot(_ runID: String) {
        precondition(preparationSlots.remove(runID) != nil, "released a preparation slot that was not held")
        scheduleLaunchPump()
    }

    private static func discard(_ item: PreparedLaunch, keepLog: Bool) {
        if case .success(let handle) = item.result { handle.abortBeforeResume() }
        if !keepLog { try? FileManager.default.removeItem(at: item.logURL) }
    }

    private func discardPreparation(_ item: PreparedLaunch, retry: Bool = false, keepLog: Bool = false) {
        launchQueue.async { [weak self] in
            Self.discard(item, keepLog: keepLog)
            self?.enqueue { worker in
                worker.releaseSlot(item.ready.runID)
                if retry, worker.isPending(item.ready), let task = worker.config.tasks.first(where: { $0.id == item.task.id }) {
                    var launch = item.ready
                    if task.needsNetwork != item.task.needsNetwork { launch.networkAvailable = nil }
                    worker.pending[launch.id]?.phase = .claimed
                    worker.queueLaunches([launch])
                }
            }
        }
    }

    private func commitPreparedLaunches(_ prepared: [PreparedLaunch]) {
        // A CLI edit or Stop can land during a stalled filesystem probe. Recheck before resuming.
        reloadFromDisk()
        let tasks = Dictionary(uniqueKeysWithValues: config.tasks.map { ($0.id, $0) })
        var staged: [StagedLaunch] = []
        var failed: [TaskDefinition] = []
        for item in prepared {
            let id = item.task.id
            let current = configError == nil && isPending(item.ready)
            if !current || tasks[id] != item.task {
                discardPreparation(item, retry: current)
                continue
            }
            guard let runtime = state.tasks[id] else { discardPreparation(item); continue }
            switch item.result {
            case .success(let handle):
                staged.append(StagedLaunch(item: item, handle: handle))
                pending[id]?.phase = .staged
                var withPID = runtime
                withPID.current?.pid = handle.pid
                withPID.current?.pidStartSeconds = handle.pidStartSeconds
                withPID.current?.pidStartMicroseconds = handle.pidStartMicroseconds
                withPID.current?.logPath = item.logURL.path
                withPID.current?.launchTimeoutMinutes = item.task.timeoutMinutes
                state.tasks[id] = withPID
            case .failure(let error):
                clearPending(id)
                recordLaunchFailure(id, in: runtime, at: item.preparedAt, message: error.localizedDescription,
                                    logPath: item.failureLogPath)
                failed.append(item.task)
                releaseSlot(item.ready.runID)
            }
        }
        guard !staged.isEmpty || !failed.isEmpty else { return }
        if persist() {
            if !staged.isEmpty {
                let batch = staged
                let deadline = ContinuousClock.now.advanced(by: editLockTimeout)
                enqueue { $0.release(batch, deadline: deadline) }
                // The claim is already visible. Publish the ready batch when release or failure changes its status.
                if failed.isEmpty { return }
            }
        } else {
            let message = warning ?? "Could not save the process identity."
            for launch in staged { failBeforeRelease(launch, message: message) }
            if !staged.isEmpty { persist() }
        }
        for task in failed { store.pruneLogs(task.id, creationID: task.creationID) }
        notify()
    }

    private func release(_ waiting: [StagedLaunch], deadline: ContinuousClock.Instant) {
        let staged = waiting.filter { launch in
            guard isPending(launch.item.ready) else {
                discardPreparation(launch.item)
                return false
            }
            return true
        }
        guard !staged.isEmpty else { return }
        let gateFailure: String?
        var starts: [String: Date] = [:]
        do {
            let acquired = try store.tryWithConfigForLaunch { latest in
                let tasks = Dictionary(uniqueKeysWithValues: latest.tasks.map { ($0.id, $0) })
                for launch in staged {
                    let item = launch.item
                    let id = item.task.id
                    // The staged definition was checked against the click on reload. It must still match under the lock.
                    guard isPending(item.ready), tasks[id] == item.task else { continue }
                    let startedAt = now()
                    // Config writers cannot invalidate this definition before the signal.
                    launch.handle.resume()
                    starts[id] = startedAt
                }
            }
            if acquired {
                gateFailure = nil
            } else if ContinuousClock.now < deadline {
                // Yield the transaction queue so Stop and config changes can precede another attempt.
                executor.queue.asyncAfter(deadline: .now() + .milliseconds(20)) { [self] in
                    release(staged, deadline: deadline)
                }
                return
            } else {
                gateFailure = TaskStore.Failure.configLockTimedOut.localizedDescription
            }
        } catch {
            gateFailure = error.localizedDescription
        }
        var released: [PreparedLaunch] = []
        var needsReload = false
        for launch in staged {
            let item = launch.item
            let id = item.task.id
            if let startedAt = starts[id] {
                state.tasks[id]?.lastStartedAt = startedAt
                state.tasks[id]?.current?.startedAt = startedAt
                clearPending(id)
                running[id] = launch.handle
                watch(id, runID: item.ready.runID, handle: launch.handle)
                releaseSlot(item.ready.runID)
                released.append(item)
            } else if let gateFailure {
                failBeforeRelease(launch, message: gateFailure)
                needsReload = true
            } else {
                // Other transactions may have updated this runtime while the lock was held.
                state.tasks[id]?.current?.pid = nil
                state.tasks[id]?.current?.pidStartSeconds = nil
                state.tasks[id]?.current?.pidStartMicroseconds = nil
                state.tasks[id]?.current?.logPath = nil
                state.tasks[id]?.current?.launchTimeoutMinutes = nil
                discardPreparation(item, retry: true)
                needsReload = true
            }
        }
        // Persist the observed release time, not time spent waiting for the PID write or config lock.
        persist()
        if needsReload { reloadFromDisk() }
        for item in released {
            store.pruneLogs(item.task.id, creationID: item.task.creationID, keep: [item.logURL.path])
        }
        notify()
    }

    private func failBeforeRelease(_ launch: StagedLaunch, message: String) {
        let item = launch.item
        clearPending(item.task.id)
        if let runtime = state.tasks[item.task.id] {
            recordLaunchFailure(item.task.id, in: runtime, at: now(), message: message, logPath: item.logURL.path)
        }
        discardPreparation(item, keepLog: true)
        store.pruneLogs(item.task.id, creationID: item.task.creationID, keep: [item.logURL.path])
    }

    private func clearPending(_ id: String) {
        if let removed = pending.removeValue(forKey: id) {
            removed.cancellation.cancel()
            removed.networkWait?.cancel()
            ready.removeAll { $0.id == id }
        }
    }

    private func recordLaunchFailure(_ id: String, in snapshot: TaskRuntimeState, at date: Date, message: String, logPath: String? = nil) {
        var taskState = snapshot
        guard taskState.finishCurrent({ $0.record(.launchFailed, startedAt: date, summary: message, logPath: logPath) }) else { return }
        state.tasks[id] = taskState
    }

    private struct Completion: Sendable {
        let id: String
        let runID: String
        let handle: any RunningTask
        let outcome: RunOutcome
    }

    private func watch(_ id: String, runID: String, handle: any RunningTask) {
        Task { [weak self] in
            let outcome = await handle.waitForExit()
            self?.enqueue { $0.receive(Completion(id: id, runID: runID, handle: handle, outcome: outcome)) }
        }
    }

    private func receive(_ completion: Completion) {
        let needsFlush = completions.isEmpty
        completions.append(completion)
        if needsFlush { enqueue { $0.flushCompletions() } }
    }

    private func flushCompletions() {
        let batch = completions
        completions = []
        var changed = false
        for completion in batch {
            if complete(completion) { changed = true }
        }
        if changed { evaluate(stateChanged: true) }
    }

    private func complete(_ completion: Completion) -> Bool {
        let id = completion.id
        let outcome = completion.outcome
        guard running[id] === completion.handle, var taskState = state.tasks[id],
              let current = taskState.current, current.runID == completion.runID else { return false }
        running[id] = nil
        let startedAt = current.startedAt ?? current.claimedAt
        let endedAt = outcome.endedAt ?? now()
        if configError == nil, let task = config.tasks.first(where: { $0.id == id }),
           case .skip(let slot, let reason) = ScheduleRules.decide(task, state: taskState, now: endedAt, calendar: calendar()) {
            recordSkip(in: &taskState, slot: slot, at: endedAt, reason: reason)
        }
        taskState.finishCurrent {
            $0.record(outcome.status, startedAt: startedAt, duration: endedAt.timeIntervalSince(startedAt),
                      exitCode: outcome.exitCode, signal: outcome.signal, summary: outcome.summary, logPath: $0.logPath)
        }
        state.tasks[id] = taskState
        return true
    }

    // MARK: Actions

    private typealias EditError = TaskEditError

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
        let affected = Array(pending.keys)
        for id in affected {
            cancelPending(id, reason: "tasks.json became unreadable before the run started.")
        }
        if !affected.isEmpty { persist() }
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
            guard let launch = pending[task.id], let current = runtime.current else { continue }
            if let preview = launch.runPreview, !preview.matchesExecutionInputs(of: task) {
                clearPending(task.id)
                recordLaunchFailure(task.id, in: runtime, at: now(), message: EditError.runPreviewChanged.localizedDescription)
                continue
            }
            if current.trigger != .manual {
                if !task.enabled {
                    cancelPending(task.id, reason: "Disabled before it started.")
                    continue
                }
                if previous?.scheduleRevision?.id != task.scheduleRevision?.id || previous?.schedule != task.schedule {
                    cancelPending(task.id, reason: "The schedule changed before the run started.")
                    continue
                }
            }
            if !task.needsNetwork, case .waitingForNetwork = pending[task.id]?.phase {
                cancelNetworkWait(task.id)
                ready.removeAll { $0.id == task.id }
                queueLaunches([ReadyLaunch(id: task.id, runID: current.runID)])
            }
        }
        for removed in old.tasks where !ids.contains(removed.id) {
            detachRun(removed.id)
            state.tasks[removed.id] = nil
            store.removeLogs(removed.id, creationID: removed.creationID)
        }
        evaluate(stateChanged: true)
        // An edit can add a network requirement to a claim queued behind a full worker pool.
        scheduleLaunchPump()
    }

    private func detachRun(_ id: String) {
        clearPending(id)
        running.removeValue(forKey: id)?.stop()
    }

    private func runNow(_ id: String, expected: RunExpectation) throws {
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
        commitClaims([claim])
        notify()
    }

    private func stop(_ task: TaskDefinition, runID: String?) throws {
        let id = task.id
        guard let current = config.tasks.first(where: { $0.id == id }) else { throw EditError.unknownTask }
        guard current.creationID == task.creationID else { throw EditError.staleTask }
        guard let runID, state.tasks[id]?.current?.runID == runID else { throw EditError.runChanged }
        if let handle = running[id] { handle.stop(); return }
        if pending[id] != nil {
            cancelPending(id, reason: "Stopped before the run started.")
            persist()
            notify()
        }
    }

    private func cancelPending(_ id: String, reason: String) {
        clearPending(id)
        guard var taskState = state.tasks[id] else { return }
        let date = now()
        guard taskState.finishCurrent({ $0.record(.stopped, startedAt: date, summary: reason, logPath: nil) }) else { return }
        state.tasks[id] = taskState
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
            try saveState(store, state)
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
    case commandConflict(TaskDefinition), runPreviewChanged
    var errorDescription: String? {
        switch self {
        case .configBroken: "tasks.json is damaged; reset it before editing."
        case .invalid(let errors): errors.joined(separator: "\n")
        case .unknownTask: "This task no longer exists."
        case .staleTask: "This task was replaced. Review the current task and try again."
        case .actionInFlight: "Another action for this task is in progress."
        case .runAlreadyActive: "This task already has a run in progress."
        case .runChanged: "The selected run has already finished or changed."
        case .runPreviewChanged: "The command or execution settings changed. Review the refreshed preview and click Run now again."
        case .unavailable: "The scheduler is waiting for the task state to become available."
        case .duplicateID: "A task with this id already exists."
        case .commandConflict: "The command changed while the editor was open (argv, PATH, or working folder). Review the refreshed form, reapply your edits, and save again."
        }
    }
}

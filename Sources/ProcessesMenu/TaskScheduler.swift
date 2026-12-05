import Foundation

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
            definition.environment.hasSameUTF8(as: task.environment) &&
            definition.keychainEnvironment.hasSameUTF8(as: task.keychainEnvironment)
    }
}

/// AppKit only sees snapshots published by the transaction queue. Their revision keeps
/// asynchronous watcher notifications from overwriting a later interactive result.
struct TaskSchedulerSnapshot: Sendable {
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
    /// Runs closed as Interrupted when state was activated after the previous app instance stopped.
    var recoveredRunIDs: Set<String> = []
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
         },
         power: any TaskPowerControl = LiveTaskPowerControl(), secrets: any TaskSecretStore = LiveKeychainSecrets()) {
        self.now = now
        self.calendar = calendar
        engine = TaskEngine(store: store, launcher: launcher, network: network, now: now, calendar: calendar, saveState: saveState,
                            power: power, secrets: secrets)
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

    /// While quitting: drops keep-awake assertions at once, without waiting for the transaction queue.
    func releasePowerAssertions() { engine.awake.releaseAll() }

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
    func stop(_ task: TaskDefinition, runID: String?) async throws {
        if let runID { noteStopRequest(runID) }
        try await perform(.stop(task, runID))
    }

    /// Runs the person asked to stop: their outcome (Stopped by you, or Interrupted for an adopted run) is not a failure to report.
    private var stopRequests: [String] = []
    private func noteStopRequest(_ runID: String) {
        stopRequests.append(runID)
        if stopRequests.count > 64 { stopRequests.removeFirst(stopRequests.count - 64) }
    }
    func wasStoppedByUser(_ runID: String) -> Bool { stopRequests.contains(runID) }
    var recoveredRunIDs: Set<String> { snapshot.recoveredRunIDs }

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

    /// A retry the scheduler will start after a failed attempt (it may be overdue while the timer catches up).
    func pendingRetry(_ id: String) -> PendingRetry? {
        guard let task = config.tasks.first(where: { $0.id == id }), let taskState = state.tasks[id] else { return nil }
        return ScheduleRules.pendingRetry(task, state: taskState)
    }

    func status(_ id: String) -> TaskDisplayStatus {
        guard let task = config.tasks.first(where: { $0.id == id }) else { return .disabled }
        if snapshot.waitingForNetwork.contains(id) { return .waitingForNetwork }
        if let current = state.tasks[id]?.current, isActive(id) { return .running(since: current.startedAt ?? current.claimedAt) }
        if !task.enabled { return .disabled }
        // The last attempt, like “Last run” and the failure dot: a later skip does not hide a failure.
        guard let runtime = state.tasks[id] else { return .waiting }
        return (runtime.lastAttempt ?? runtime.history.last).map(TaskDisplayStatus.finished) ?? .waiting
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

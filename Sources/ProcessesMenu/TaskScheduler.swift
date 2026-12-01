import Foundation
import Network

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

/// Owns tasks.json/state.json and every run. Time comes from `now`, so all rules run under a fake clock in checks.
/// Persistence order makes crashes safe: a slot is written as claimed before its process starts, the PID right after,
/// and the result before the claim is cleared.
@MainActor
final class TaskScheduler {
    let store: TaskStore
    let launcher: any TaskLauncher
    let network: any NetworkWaiter
    var now: () -> Date
    var calendar: () -> Calendar
    var networkTimeout: TimeInterval = 60
    /// Receives the next wall-clock time evaluate() must run (nil: nothing scheduled).
    var armTimer: ((Date?) -> Void)?
    var onChange: (() -> Void)?

    private(set) var config = TaskConfig()
    private(set) var state = TaskStateFile()
    /// tasks.json could not be read: nothing runs and editing is blocked until reset.
    private(set) var configError: (message: String, backup: String?)?
    private(set) var warning: String?
    private(set) var nextWake: Date?
    private var running: [String: any RunningTask] = [:]
    private var pending: [String: Task<Void, Never>] = [:]
    private var waitingForNetwork: Set<String> = []
    private var started = false

    init(store: TaskStore, launcher: any TaskLauncher = LiveTaskLauncher(), network: any NetworkWaiter = LiveNetworkWaiter(),
         now: @escaping () -> Date = Date.init, calendar: @escaping () -> Calendar = { Calendar.current }) {
        self.store = store
        self.launcher = launcher
        self.network = network
        self.now = now
        self.calendar = calendar
    }

    // MARK: Lifecycle

    func start() {
        guard !started else { return }
        started = true
        switch store.loadConfig() {
        case .loaded(let loaded): config = loaded
        case .missing: config = TaskConfig()
        case .broken(let message, let backup):
            configError = (message, backup)
            config = TaskConfig()
        }
        let (loadedState, stateWarning) = store.loadState()
        state = loadedState
        warning = stateWarning
        guard configError == nil else { notify(); return }
        let ids = Set(config.tasks.map(\.id))
        for task in config.tasks where state.tasks[task.id] == nil { state.tasks[task.id] = TaskRuntimeState(anchor: wholeSecond(now())) }
        for id in state.tasks.keys where !ids.contains(id) { state.tasks[id] = nil }
        recover()
        persist()
        evaluate()
    }

    /// Resolves runs that were in progress when the app last stopped, without losing or repeating them.
    private func recover() {
        for task in config.tasks {
            guard var taskState = state.tasks[task.id], let current = taskState.current else { continue }
            let logURL = current.logPath.map { URL(fileURLWithPath: $0) }
            let startedAt = current.startedAt ?? current.claimedAt
            var neverRan = true
            if let pid = current.pid, let seconds = current.pidStartSeconds, let micro = current.pidStartMicroseconds {
                if launcher.isSuspended(pid: pid, seconds: seconds, microseconds: micro) {
                    // Saved but never resumed: the command did not run.
                    launcher.discard(pid: pid, seconds: seconds, microseconds: micro)
                } else {
                    neverRan = false
                    let remaining = Double(task.timeoutMinutes) * 60 - now().timeIntervalSince(startedAt)
                    if let handle = launcher.adopt(pid: pid, seconds: seconds, microseconds: micro, timeout: max(0, remaining), logURL: logURL) {
                        running[task.id] = handle
                        watch(task.id, handle: handle)
                        continue
                    }
                    taskState.append(RunRecord(id: current.runID, slot: current.slot, trigger: current.trigger, startedAt: startedAt,
                                               duration: 0, status: .interrupted,
                                               summary: "The app stopped during this run; the exit code is unknown.", logPath: current.logPath))
                }
            } else if let found = launcher.findUnstarted(argv: task.argv(), claimedAt: current.claimedAt) {
                // Crash between spawn and saving the PID: the process is still suspended and never ran.
                launcher.discard(pid: found.pid, seconds: found.seconds, microseconds: found.microseconds)
            }
            if neverRan && current.trigger != .manual {
                // Claimed but never ran: give the slot back so it runs once now.
                taskState.lastDueAt = current.previousDueAt
            }
            taskState.current = nil
            state.tasks[task.id] = taskState
        }
    }

    // MARK: Scheduling

    /// Starts due runs, records skipped slots and arms the timer for the next one. Cheap; call on any wake-up.
    func evaluate() {
        guard started, configError == nil else { armTimer?(nil); return }
        let date = now()
        let calendar = calendar()
        for task in config.tasks {
            guard var taskState = state.tasks[task.id] else { continue }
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
                taskState.lastDueAt = slot
                taskState.append(RunRecord(id: shortID(), slot: slot, trigger: .scheduled, startedAt: date, duration: 0,
                                           status: .skipped, summary: reason))
                state.tasks[task.id] = taskState
                persist()
            case .run(let slot, let catchUp):
                begin(task, slot: slot, trigger: catchUp ? .catchUp : .scheduled)
            }
        }
        let wake = config.tasks.compactMap { task in
            state.tasks[task.id].flatMap { ScheduleRules.nextRun(task, state: $0, now: date, calendar: calendar) }
        }.min()
        nextWake = wake
        armTimer?(wake)
        notify()
    }

    private func begin(_ task: TaskDefinition, slot: Date?, trigger: RunTrigger) {
        guard var taskState = state.tasks[task.id], taskState.current == nil, pending[task.id] == nil else { return }
        let runID = shortID()
        taskState.current = CurrentRun(runID: runID, slot: slot, trigger: trigger, claimedAt: now(), previousDueAt: taskState.lastDueAt)
        if let slot { taskState.lastDueAt = slot }
        state.tasks[task.id] = taskState
        persist() // write-ahead: the claim exists before any process does
        pending[task.id] = Task { [weak self] in
            guard let self else { return }
            var notes: [String] = []
            if task.needsNetwork {
                waitingForNetwork.insert(task.id)
                notify()
                let online = await network.waitForNetwork(timeout: networkTimeout)
                waitingForNetwork.remove(task.id)
                if !online { notes.append("no network after \(Int(networkTimeout)) s; starting anyway") }
            }
            guard !Task.isCancelled else { return }
            launch(task.id, runID: runID, notes: notes)
            pending[task.id] = nil
            notify()
        }
        notify()
    }

    private func launch(_ id: String, runID: String, notes: [String]) {
        guard let task = config.tasks.first(where: { $0.id == id }), var taskState = state.tasks[id],
              let current = taskState.current, current.runID == runID else { return }
        let startedAt = now()
        let logURL = store.logDirectory(id).appendingPathComponent("\(TaskStore.stampFormatter.string(from: startedAt))-\(runID).log")
        var request = LaunchRequest(taskID: id, runID: runID, name: task.name, argv: task.argv(),
                                    workingDirectory: task.expandedWorkingDirectory,
                                    environment: LaunchRequest.environment(for: task, runID: runID),
                                    timeout: Double(task.timeoutMinutes) * 60, logURL: logURL)
        request.notes = notes
        taskState.lastStartedAt = startedAt
        do {
            let handle = try launcher.launch(request)
            taskState.current?.startedAt = startedAt
            taskState.current?.pid = handle.pid
            taskState.current?.pidStartSeconds = handle.pidStartSeconds
            taskState.current?.pidStartMicroseconds = handle.pidStartMicroseconds
            taskState.current?.logPath = logURL.path
            state.tasks[id] = taskState
            persist()
            running[id] = handle
            handle.resume() // only now, with the PID saved, may the command run
            store.pruneLogs(id, keep: [logURL.path])
            watch(id, handle: handle)
        } catch {
            taskState.current = nil
            let exists = FileManager.default.fileExists(atPath: logURL.path)
            taskState.append(RunRecord(id: runID, slot: current.slot, trigger: current.trigger, startedAt: startedAt, duration: 0,
                                       status: .launchFailed, summary: error.localizedDescription, logPath: exists ? logURL.path : nil))
            state.tasks[id] = taskState
            persist()
            store.pruneLogs(id)
        }
        notify()
    }

    private func watch(_ id: String, handle: any RunningTask) {
        Task { [weak self] in
            let outcome = await handle.waitForExit()
            self?.complete(id, outcome: outcome)
        }
    }

    private func complete(_ id: String, outcome: RunOutcome) {
        running[id] = nil
        guard var taskState = state.tasks[id], let current = taskState.current else { evaluate(); return }
        let startedAt = current.startedAt ?? current.claimedAt
        taskState.append(RunRecord(id: current.runID, slot: current.slot, trigger: current.trigger, startedAt: startedAt,
                                   duration: max(0, now().timeIntervalSince(startedAt)), status: outcome.status,
                                   exitCode: outcome.exitCode, signal: outcome.signal, summary: outcome.summary,
                                   logPath: current.logPath))
        taskState.current = nil
        state.tasks[id] = taskState
        persist()
        evaluate()
    }

    // MARK: Actions

    enum EditError: LocalizedError {
        case configBroken, invalid([String]), unknownTask
        var errorDescription: String? {
            switch self {
            case .configBroken: "tasks.json is damaged; reset it before editing."
            case .invalid(let errors): errors.joined(separator: "\n")
            case .unknownTask: "This task no longer exists."
            }
        }
    }

    func add(_ task: TaskDefinition) throws {
        guard configError == nil else { throw EditError.configBroken }
        let errors = task.validationErrors
        guard errors.isEmpty else { throw EditError.invalid(errors) }
        var updated = config
        updated.tasks.append(task)
        try store.save(updated)
        config = updated
        state.tasks[task.id] = TaskRuntimeState(anchor: wholeSecond(now()))
        persist()
        evaluate()
    }

    func update(_ task: TaskDefinition) throws {
        guard configError == nil else { throw EditError.configBroken }
        guard let index = config.tasks.firstIndex(where: { $0.id == task.id }) else { throw EditError.unknownTask }
        let errors = task.validationErrors
        guard errors.isEmpty else { throw EditError.invalid(errors) }
        let old = config.tasks[index]
        var updated = config
        updated.tasks[index] = task
        try store.save(updated)
        config = updated
        // A changed schedule or re-enabling starts counting from now instead of catching up old slots.
        if old.schedule != task.schedule || (!old.enabled && task.enabled) {
            state.tasks[task.id]?.anchor = wholeSecond(now())
            persist()
        }
        evaluate()
    }

    /// Disabling lets a run in progress finish; use stop() to end it.
    func setEnabled(_ id: String, _ enabled: Bool) throws {
        guard var task = config.tasks.first(where: { $0.id == id }) else { throw EditError.unknownTask }
        task.enabled = enabled
        guard configError == nil else { throw EditError.configBroken }
        guard let index = config.tasks.firstIndex(where: { $0.id == id }) else { throw EditError.unknownTask }
        var updated = config
        updated.tasks[index] = task
        try store.save(updated)
        config = updated
        if enabled { state.tasks[id]?.anchor = wholeSecond(now()); persist() }
        if !enabled, pending[id] != nil, running[id] == nil { cancelPending(id, reason: "Disabled before it started.") }
        evaluate()
    }

    func delete(_ id: String) throws {
        guard configError == nil else { throw EditError.configBroken }
        var updated = config
        updated.tasks.removeAll { $0.id == id }
        try store.save(updated)
        config = updated
        pending[id]?.cancel()
        pending[id] = nil
        running[id]?.stop()
        running[id] = nil
        state.tasks[id] = nil
        persist()
        store.removeLogs(id)
        evaluate()
    }

    func runNow(_ id: String) {
        guard configError == nil, let task = config.tasks.first(where: { $0.id == id }) else { return }
        begin(task, slot: nil, trigger: .manual)
    }

    func stop(_ id: String) {
        if let handle = running[id] { handle.stop(); return }
        if pending[id] != nil { cancelPending(id, reason: "Stopped while waiting for the network.") }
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
    func resetBrokenConfig() throws {
        guard configError != nil else { return }
        try store.save(TaskConfig())
        configError = nil
        config = TaskConfig()
        started = false
        start()
    }

    // MARK: Queries

    var tasks: [TaskDefinition] { config.tasks }
    func runtime(_ id: String) -> TaskRuntimeState? { state.tasks[id] }
    func isActive(_ id: String) -> Bool { running[id] != nil || pending[id] != nil }
    func tail(_ id: String, lines: Int = 8) -> [String]? { running[id]?.tail(lines) }

    func nextRun(_ id: String) -> Date? {
        guard let task = config.tasks.first(where: { $0.id == id }), let taskState = state.tasks[id] else { return nil }
        return ScheduleRules.nextRun(task, state: taskState, now: now(), calendar: calendar())
    }

    func status(_ id: String) -> TaskDisplayStatus {
        guard let task = config.tasks.first(where: { $0.id == id }) else { return .disabled }
        if waitingForNetwork.contains(id) { return .waitingForNetwork }
        if let current = state.tasks[id]?.current, isActive(id) { return .running(since: current.startedAt ?? current.claimedAt) }
        if !task.enabled { return .disabled }
        return state.tasks[id]?.history.last.map(TaskDisplayStatus.finished) ?? .waiting
    }

    /// Enabled tasks whose most recent real attempt failed (menu bar indicator).
    var failedTaskNames: [String] {
        config.tasks.filter { task in
            task.enabled && state.tasks[task.id]?.lastAttempt.map { $0.status.isFailure } == true
        }.map(\.name)
    }

    /// For checks: waits for network waits, launches and runs to finish.
    func waitUntilIdle() async {
        while !pending.isEmpty || !running.isEmpty {
            for task in pending.values { await task.value }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    // MARK: Helpers

    private func persist() {
        do { try store.save(state) }
        catch { warning = "Could not save task state: \(error.localizedDescription)" }
    }

    private func notify() { onChange?() }
    private func shortID() -> String { String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).lowercased() }
    private func wholeSecond(_ date: Date) -> Date { Date(timeIntervalSince1970: floor(date.timeIntervalSince1970)) }
}

import Foundation

// claim → network wait → prepare (suspended spawn) → stage (durable PID) → resume under the config lock.

// MARK: Launch pipeline

extension TaskEngine {
    /// Where a claimed run is between its durable claim and `running`. Exactly one phase per pending task.
    enum LaunchPhase: Equatable {
        /// Queued in `ready` for the launch pump.
        case claimed
        /// A network probe identified by its wait ID is outstanding.
        case waitingForNetwork(UUID)
        /// Holds a preparation slot; the suspended child may exist on a worker thread.
        case preparing
        /// The PID is durable; resume waits for the config lock.
        case staged
    }

    struct PendingLaunch {
        let runPreview: TaskRunPreview?
        /// Extra log header lines for this claim, e.g. a manual run on battery.
        var notes: [String] = []
        let cancellation = TaskWorkCancellation()
        var phase = LaunchPhase.claimed
        var networkWait: Task<Void, Never>?
    }

    struct ReadyLaunch: Sendable {
        let id: String
        let runID: String
        var networkAvailable: Bool?
    }

    struct PreparedLaunch: Sendable {
        let ready: ReadyLaunch
        let task: TaskDefinition
        let preparedAt: Date
        let logURL: URL
        let failureLogPath: String?
        let result: Result<any RunningTask, any Error>
    }

    struct StagedLaunch: Sendable {
        let item: PreparedLaunch
        let handle: any RunningTask
    }

    func claim(_ task: TaskDefinition, slot: Date?, trigger: RunTrigger, runPreview: TaskRunPreview? = nil,
               retry: RetryAttempt? = nil) -> ReadyLaunch? {
        guard var taskState = state.tasks[task.id], taskState.current == nil, pending[task.id] == nil else { return nil }
        let runID = shortID()
        taskState.current = CurrentRun(runID: runID, slot: slot, trigger: trigger, claimedAt: now(), retry: retry)
        // Any new attempt (a due slot, Run now or the retry itself) replaces a pending retry.
        taskState.pendingRetry = nil
        if let slot { taskState.lastDueAt = slot }
        state.tasks[task.id] = taskState
        pending[task.id] = PendingLaunch(runPreview: runPreview)
        return ReadyLaunch(id: task.id, runID: runID)
    }

    /// Persist every consumed slot in the batch before any launch enters preparation.
    func commitClaims(_ claims: [ReadyLaunch]) {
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

    func queueLaunches(_ launches: [ReadyLaunch]) {
        guard !launches.isEmpty else { return }
        ready.append(contentsOf: launches)
        scheduleLaunchPump()
    }

    func scheduleLaunchPump() {
        // Classify new claims even when every preparation slot is occupied.
        guard !launchPumpScheduled, !ready.isEmpty else { return }
        launchPumpScheduled = true
        enqueue { $0.prepareLaunches() }
    }

    func isPending(_ launch: ReadyLaunch) -> Bool {
        pending[launch.id] != nil && state.tasks[launch.id]?.current?.runID == launch.runID
    }

    func prepareLaunches() {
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

    func startNetworkWait(_ launch: ReadyLaunch) {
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

    func cancelNetworkWait(_ id: String) {
        pending[id]?.networkWait?.cancel()
        pending[id]?.networkWait = nil
        if case .waitingForNetwork = pending[id]?.phase { pending[id]?.phase = .claimed }
    }

    func startPreparation(_ launch: ReadyLaunch, task: TaskDefinition, cancellation: TaskWorkCancellation) {
        precondition(preparationSlots.count < launchLimit && preparationSlots.insert(launch.runID).inserted,
                     "a run holds at most one preparation slot")
        pending[launch.id]?.phase = .preparing
        let approvedArgv = pending[launch.id]?.runPreview?.argv
        let notes = pending[launch.id]?.notes ?? []
        launchQueue.async { [weak self, store, launcher, secrets, now, networkTimeout] in
            let item = Self.prepareLaunch(launch, task: task, approvedArgv: approvedArgv, notes: notes, cancellation: cancellation,
                                          store: store, launcher: launcher, secrets: secrets, now: now, networkTimeout: networkTimeout)
            if let self {
                self.enqueue { $0.receivePreparation(item, for: launch) }
            } else if let item {
                Self.discard(item, keepLog: false)
            }
        }
    }

    static func prepareLaunch(_ launch: ReadyLaunch, task: TaskDefinition, approvedArgv: [String]?, notes: [String] = [],
                                      cancellation: TaskWorkCancellation, store: TaskStore,
                                      launcher: any TaskLauncher, secrets: any TaskSecretStore, now: @Sendable () -> Date,
                                      networkTimeout: TimeInterval) -> PreparedLaunch? {
        guard !cancellation.isCancelled else { return nil }
        let preparedAt = now()
        let logURL = store.runLogURL(taskID: task.id, creationID: task.creationID, runID: launch.runID, startedAt: preparedAt)
        // Keychain values exist only in this request's environment. A failure message names the item, not a value.
        let secretValues: [String: String]
        do { secretValues = try TaskKeychain.resolve(task.keychainEnvironment, from: secrets) } catch {
            guard !cancellation.isCancelled else { return nil }
            return PreparedLaunch(ready: launch, task: task, preparedAt: preparedAt, logURL: logURL, failureLogPath: nil,
                                  result: .failure(error))
        }
        // PATH resolution may have changed on disk since the click. For that run use the argv actually shown.
        var request = LaunchRequest(taskID: task.id, runID: launch.runID, name: task.name, argv: approvedArgv ?? task.argv(),
                                    workingDirectory: task.expandedWorkingDirectory,
                                    environment: LaunchRequest.environment(for: task, runID: launch.runID, secrets: secretValues),
                                    timeout: Double(task.timeoutMinutes) * 60, logURL: logURL)
        request.notes = notes
        if task.needsNetwork, launch.networkAvailable == false {
            request.notes.append("no network after \(Int(networkTimeout)) s; starting anyway")
        }
        if !secretValues.isEmpty {
            request.notes.append("from Keychain: " + secretValues.keys.sorted().joined(separator: ", "))
        }
        guard !cancellation.isCancelled else { return nil }
        let result = Result { try launcher.launch(request) }
        let failureLogPath: String?
        if case .failure = result, FileManager.default.fileExists(atPath: logURL.path) { failureLogPath = logURL.path }
        else { failureLogPath = nil }
        return PreparedLaunch(ready: launch, task: task, preparedAt: preparedAt, logURL: logURL,
                              failureLogPath: failureLogPath, result: result)
    }

    func receivePreparation(_ item: PreparedLaunch?, for launch: ReadyLaunch) {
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
    func releaseSlot(_ runID: String) {
        precondition(preparationSlots.remove(runID) != nil, "released a preparation slot that was not held")
        scheduleLaunchPump()
    }

    static func discard(_ item: PreparedLaunch, keepLog: Bool) {
        if case .success(let handle) = item.result { handle.abortBeforeResume() }
        if !keepLog { try? FileManager.default.removeItem(at: item.logURL) }
    }

    func discardPreparation(_ item: PreparedLaunch, retry: Bool = false, keepLog: Bool = false) {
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

    func commitPreparedLaunches(_ prepared: [PreparedLaunch]) {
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

    func release(_ waiting: [StagedLaunch], deadline: ContinuousClock.Instant) {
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
                keepAwakeIfNeeded(item.task, runID: item.ready.runID)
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

    func failBeforeRelease(_ launch: StagedLaunch, message: String) {
        let item = launch.item
        clearPending(item.task.id)
        if let runtime = state.tasks[item.task.id] {
            recordLaunchFailure(item.task.id, in: runtime, at: now(), message: message, logPath: item.logURL.path)
        }
        discardPreparation(item, keepLog: true)
        store.pruneLogs(item.task.id, creationID: item.task.creationID, keep: [item.logURL.path])
    }

    func clearPending(_ id: String) {
        if let removed = pending.removeValue(forKey: id) {
            removed.cancellation.cancel()
            removed.networkWait?.cancel()
            ready.removeAll { $0.id == id }
        }
    }

    func recordLaunchFailure(_ id: String, in snapshot: TaskRuntimeState, at date: Date, message: String, logPath: String? = nil,
                             allowRetry: Bool = true) {
        var taskState = snapshot
        let task = allowRetry && configError == nil ? config.tasks.first(where: { $0.id == id }) : nil
        guard taskState.finishAttempt(of: task, { $0.record(.launchFailed, startedAt: date, summary: message, logPath: logPath) }) else { return }
        state.tasks[id] = taskState
    }
}

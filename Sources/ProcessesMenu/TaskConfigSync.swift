import Foundation

// Loading, activating and reloading tasks.json and state.json, including log migrations.

// MARK: Config sync

extension TaskEngine {
    func loadState() {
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

    func activateLoadedState() {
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

    func suspendForBrokenConfig(message: String, backup: String?) {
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
    func apply(_ updated: TaskConfig) {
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
            if let retry = runtime.pendingRetry {
                if ScheduleRules.keepsPendingRetry(retry, task: task, previous: previous), let policy = task.retry {
                    // A changed count changes the total: retry 1/3 becomes 1/2.
                    runtime.pendingRetry?.attempt.total = policy.count
                } else {
                    runtime.pendingRetry = nil
                }
            }
            if let attempt = runtime.current?.retry, let policy = task.retry, attempt.number <= policy.count {
                runtime.current?.retry?.total = policy.count
            }
            state.tasks[task.id] = runtime
            guard let launch = pending[task.id], let current = runtime.current else { continue }
            if let preview = launch.runPreview, !preview.matchesExecutionInputs(of: task) {
                clearPending(task.id)
                recordLaunchFailure(task.id, in: runtime, at: now(), message: EditError.runPreviewChanged.localizedDescription,
                                    allowRetry: false)
                continue
            }
            if current.trigger != .manual {
                if !task.enabled {
                    cancelPending(task.id, reason: "Disabled before it started.")
                    continue
                }
                // A claimed retry, like a pending one, belongs to no schedule slot: a schedule edit keeps it,
                // but it goes with the command, environment or policy that earned it.
                if current.trigger == .retry {
                    if let attempt = current.retry, !ScheduleRules.keepsRetry(attempt, task: task, previous: previous) {
                        cancelPending(task.id, reason: "The task changed before the retry started.")
                        continue
                    }
                } else if previous?.scheduleRevision?.id != task.scheduleRevision?.id || previous?.schedule != task.schedule {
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

    func detachRun(_ id: String) {
        clearPending(id)
        running.removeValue(forKey: id)?.stop()
    }
}

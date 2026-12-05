import Foundation

// Exit watchers, completion records and recovery of runs that outlived the previous app instance.

// MARK: Completion

extension TaskEngine {
    /// Watches verified survivors and accounts for ambiguous claims without signalling a process or replaying a slot.
    func recover() {
        recoveredRunIDs = []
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
                    keepAwakeIfNeeded(task, runID: current.runID)
                    watch(task.id, runID: current.runID, handle: handle)
                    continue
                }
            }
            recoveredRunIDs.insert(current.runID)
            taskState.finishCurrent {
                $0.record(.interrupted, startedAt: $0.startedAt ?? $0.claimedAt,
                          summary: "The app stopped during this run; its outcome is unknown.", logPath: $0.logPath)
            }
            state.tasks[task.id] = taskState
        }
    }

    struct Completion: Sendable {
        let id: String
        let runID: String
        let handle: any RunningTask
        let outcome: RunOutcome
    }

    func watch(_ id: String, runID: String, handle: any RunningTask) {
        Task { [weak self] in
            let outcome = await handle.waitForExit()
            self?.enqueue { $0.receive(Completion(id: id, runID: runID, handle: handle, outcome: outcome)) }
        }
    }

    func receive(_ completion: Completion) {
        let needsFlush = completions.isEmpty
        completions.append(completion)
        if needsFlush { enqueue { $0.flushCompletions() } }
    }

    func flushCompletions() {
        let batch = completions
        completions = []
        var changed = false
        for completion in batch {
            if complete(completion) { changed = true }
        }
        if changed { evaluate(stateChanged: true) }
    }

    func complete(_ completion: Completion) -> Bool {
        let id = completion.id
        let outcome = completion.outcome
        // Exit, Stop, timeout, or a run detached by a delete: the process no longer runs.
        awake.release(runID: completion.runID)
        let stoppedByUser = stopRequests.remove(completion.runID) != nil
        guard running[id] === completion.handle, var taskState = state.tasks[id],
              let current = taskState.current, current.runID == completion.runID else { return false }
        running[id] = nil
        let startedAt = current.startedAt ?? current.claimedAt
        let endedAt = outcome.endedAt ?? now()
        let task = configError == nil ? config.tasks.first(where: { $0.id == id }) : nil
        if let task, case .skip(let slot, let reason) = ScheduleRules.decide(task, state: taskState, now: endedAt, calendar: calendar()) {
            recordSkip(in: &taskState, slot: slot, at: endedAt, reason: reason)
        }
        taskState.finishAttempt(of: stoppedByUser ? nil : task) {
            $0.record(outcome.status, startedAt: startedAt, duration: endedAt.timeIntervalSince(startedAt),
                      exitCode: outcome.exitCode, signal: outcome.signal, summary: outcome.summary, logPath: $0.logPath)
        }
        state.tasks[id] = taskState
        return true
    }
}

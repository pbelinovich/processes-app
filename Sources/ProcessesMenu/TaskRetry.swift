import Foundation

// Retry on failure: after an attempt ends Failed or Could not start, up to `count` more attempts run
// `delayMinutes` apart. A pending retry lives in state.json, never consumes a schedule slot and is
// dropped when a regular slot comes due, on Run now, on disabling the task, on editing its command, folder,
// PATH, environment or Keychain references, or when the policy no longer covers it.

/// tasks.json: `"retry": {"count": 3, "delayMinutes": 5}`.
struct TaskRetryPolicy: Codable, Equatable, Sendable {
    var count: Int
    var delayMinutes: Int

    static let counts = 1...5
    static let delays = 1...60
    static let rangeProblem = "Retry on failure: 1–5 times, 1–60 minutes apart."

    var isValid: Bool { Self.counts.contains(count) && Self.delays.contains(delayMinutes) }
    /// "retry 3× / 5 min"
    var summary: String { "retry \(count)× / \(delayMinutes) min" }
}

/// Which retry a run is: `number` of `total`.
struct RetryAttempt: Codable, Equatable, Sendable {
    var number: Int
    var total: Int

    var isValid: Bool { (1...TaskRetryPolicy.counts.upperBound).contains(number) && (number...TaskRetryPolicy.counts.upperBound).contains(total) }
    /// "retry 1/3"
    var label: String { "retry \(number)/\(total)" }
}

/// A retry waiting for its time.
struct PendingRetry: Codable, Equatable, Sendable {
    var at: Date
    var attempt: RetryAttempt

    var isValid: Bool { at.isTaskTimestamp && attempt.isValid }
}

extension ScheduleRules {
    /// Only an attempt that ran the command and failed, or could not start it, earns a retry.
    static func retriesAfter(_ status: RunStatus) -> Bool { status == .failed || status == .launchFailed }

    /// The retry that follows `record`, or nil once the policy is used up or the task cannot run.
    static func retry(after record: RunRecord, task: TaskDefinition?) -> PendingRetry? {
        guard let task, task.enabled, task.isRunnable, let policy = task.retry, policy.isValid,
              retriesAfter(record.status) else { return nil }
        let number = (record.trigger == .retry ? record.retry?.number ?? policy.count : 0) + 1
        guard number <= policy.count else { return nil }
        let ended = record.startedAt.addingTimeInterval(record.duration)
        let at = ended.addingTimeInterval(Double(policy.delayMinutes) * 60)
        guard at.isTaskTimestamp else { return nil }
        return PendingRetry(at: at, attempt: RetryAttempt(number: number, total: policy.count))
    }

    /// The pending retry the scheduler will start, or nil when the task cannot run it.
    /// Its total follows the current policy (the count may have changed since it was planned).
    static func pendingRetry(_ task: TaskDefinition, state: TaskRuntimeState) -> PendingRetry? {
        guard task.enabled, task.isRunnable, let policy = task.retry, policy.isValid,
              var pending = state.pendingRetry, pending.attempt.number <= policy.count else { return nil }
        pending.attempt.total = policy.count
        return pending
    }

    /// An edit keeps a retry (pending or claimed) only while the task still runs the same command, folder, PATH,
    /// environment and Keychain references with a policy that covers it.
    static func keepsRetry(_ attempt: RetryAttempt, task: TaskDefinition, previous: TaskDefinition?) -> Bool {
        guard task.enabled, let policy = task.retry, policy.isValid, attempt.number <= policy.count else { return false }
        guard let previous else { return true }
        return task.hasSameExecutionInputs(as: previous) && task.environment.hasSameUTF8(as: previous.environment) &&
            task.keychainEnvironment.hasSameUTF8(as: previous.keychainEnvironment)
    }

    static func keepsPendingRetry(_ pending: PendingRetry, task: TaskDefinition, previous: TaskDefinition?) -> Bool {
        keepsRetry(pending.attempt, task: task, previous: previous)
    }
}

extension TaskRuntimeState {
    /// Closes the current claim like `finishCurrent` and plans the next retry when the attempt failed.
    @discardableResult
    mutating func finishAttempt(of task: TaskDefinition?, _ record: (CurrentRun) -> RunRecord) -> Bool {
        guard finishCurrent(record) else { return false }
        pendingRetry = history.last.flatMap { ScheduleRules.retry(after: $0, task: task) }
        return true
    }
}

// MARK: Engine

extension TaskEngine {
    func retryIsDue(_ task: TaskDefinition, at date: Date) -> Bool {
        guard let taskState = state.tasks[task.id], taskState.current == nil, pending[task.id] == nil,
              let retry = ScheduleRules.pendingRetry(task, state: taskState) else { return false }
        return retry.at <= date
    }

    /// A due retry starts when no regular slot is due (a due slot supersedes it, see `evaluate`).
    func claimDueRetry(_ task: TaskDefinition, at date: Date) -> ReadyLaunch? {
        guard retryIsDue(task, at: date), let retry = state.tasks[task.id].flatMap({ ScheduleRules.pendingRetry(task, state: $0) })
        else { return nil }
        return claim(task, slot: nil, trigger: .retry, retry: retry.attempt)
    }

    /// The earliest pending retry time of a task the scheduler can run.
    func retryWake(_ task: TaskDefinition) -> Date? {
        state.tasks[task.id].flatMap { ScheduleRules.pendingRetry(task, state: $0)?.at }
    }
}

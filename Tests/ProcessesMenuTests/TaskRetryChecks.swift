import Foundation
import Darwin
import Testing
@testable import ProcessesMenu

// TASK-R7-8: retry on failure under a fake clock and a fake launcher. No process is started.

private func at(_ text: String, _ zone: String = "Europe/Berlin") -> Date {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: zone)!
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return formatter.date(from: text.count == 16 ? text + ":00" : text)!
}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date
    var now: Date {
        get { lock.withLock { date } }
        set { lock.withLock { date = newValue } }
    }
    var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return calendar
    }
    init(_ now: Date) { date = now }
}

/// Finishes with its outcome as soon as it is resumed.
private final class InstantRun: RunningTask, @unchecked Sendable {
    let pid: pid_t
    let pidStartSeconds: UInt64 = 1_000
    let pidStartMicroseconds: UInt64 = 7
    private let lock = NSLock()
    private let planned: RunOutcome
    private var outcome: RunOutcome?
    private var waiters: [CheckedContinuation<RunOutcome, Never>] = []

    init(pid: pid_t, outcome: RunOutcome) {
        self.pid = pid
        planned = outcome
    }
    func tail(_ count: Int) -> [String] { [] }
    func resume() { finish(planned) }
    func abortBeforeResume() { finish(RunOutcome(status: .launchFailed)) }
    func stop() { finish(RunOutcome(status: .stopped, signal: SIGTERM)) }
    private func finish(_ value: RunOutcome) {
        let ready = lock.withLock { () -> [CheckedContinuation<RunOutcome, Never>] in
            guard outcome == nil else { return [] }
            outcome = value
            defer { waiters.removeAll() }
            return waiters
        }
        ready.forEach { $0.resume(returning: value) }
    }
    func waitForExit() async -> RunOutcome {
        await withCheckedContinuation { continuation in
            let done = lock.withLock {
                if outcome == nil { waiters.append(continuation) }
                return outcome
            }
            if let done { continuation.resume(returning: done) }
        }
    }
}

/// Each launch takes the next planned outcome (default: success); `nil` in the plan means the launch itself fails.
private final class PlannedLauncher: TaskLauncher, @unchecked Sendable {
    private let lock = NSLock()
    private var plan: [RunOutcome?] = []
    private var submitted: [LaunchRequest] = []

    var requests: [LaunchRequest] { lock.withLock { submitted } }
    func then(_ outcomes: RunOutcome?...) { lock.withLock { plan.append(contentsOf: outcomes) } }

    func launch(_ request: LaunchRequest) throws -> any RunningTask {
        try lock.withLock {
            submitted.append(request)
            let next = plan.isEmpty ? RunOutcome(status: .succeeded, exitCode: 0) : plan.removeFirst()
            guard let next else { throw LaunchFailure(message: "“tool” was not found in PATH.") }
            return InstantRun(pid: pid_t(41_000 + submitted.count), outcome: next)
        }
    }
    func adopt(pid: pid_t, seconds: UInt64, microseconds: UInt64, timeout: TimeInterval, logURL: URL?, marker: String?) -> (any RunningTask)? { nil }
}

private struct FixedNetwork: NetworkWaiter {
    let online: Bool
    func waitForNetwork(timeout: TimeInterval) async -> Bool { online }
}

private final class SwitchablePower: TaskPowerControl, @unchecked Sendable {
    private let lock = NSLock()
    private var battery = false
    var onBattery: Bool {
        get { lock.withLock { battery } }
        set { lock.withLock { battery = newValue } }
    }
    func preventIdleSleep(name: String) -> UInt32? { 1 }
    func allowIdleSleep(_ assertion: UInt32) {}
    func isOnBatteryPower() -> Bool { onBattery }
}

private let failed = RunOutcome(status: .failed, exitCode: 2)

/// Keeps running until stopped, then ends Failed: a non-zero exit that races the person's Stop.
private final class RacingStopRun: RunningTask, @unchecked Sendable {
    let pid: pid_t = 42_001
    let pidStartSeconds: UInt64 = 1_000
    let pidStartMicroseconds: UInt64 = 7
    private let lock = NSLock()
    private var outcome: RunOutcome?
    private var waiters: [CheckedContinuation<RunOutcome, Never>] = []

    func tail(_ count: Int) -> [String] { [] }
    func resume() {}
    func abortBeforeResume() { finish(RunOutcome(status: .launchFailed)) }
    func stop() { finish(RunOutcome(status: .failed, exitCode: 1)) }
    private func finish(_ value: RunOutcome) {
        let ready = lock.withLock { () -> [CheckedContinuation<RunOutcome, Never>] in
            guard outcome == nil else { return [] }
            outcome = value
            defer { waiters.removeAll() }
            return waiters
        }
        ready.forEach { $0.resume(returning: value) }
    }
    func waitForExit() async -> RunOutcome {
        await withCheckedContinuation { continuation in
            let done = lock.withLock {
                if outcome == nil { waiters.append(continuation) }
                return outcome
            }
            if let done { continuation.resume(returning: done) }
        }
    }
}

private final class RacingStopLauncher: TaskLauncher, @unchecked Sendable {
    func launch(_ request: LaunchRequest) throws -> any RunningTask { RacingStopRun() }
    func adopt(pid: pid_t, seconds: UInt64, microseconds: UInt64, timeout: TimeInterval, logURL: URL?, marker: String?) -> (any RunningTask)? { nil }
}

/// Online while open; while closed, a network wait lasts until the gate opens.
private final class GatedNetwork: NetworkWaiter, @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = true
    private var waiters: [CheckedContinuation<Bool, Never>] = []

    func close() { lock.withLock { isOpen = false } }
    func open() {
        let ready = lock.withLock { () -> [CheckedContinuation<Bool, Never>] in
            isOpen = true
            defer { waiters.removeAll() }
            return waiters
        }
        ready.forEach { $0.resume(returning: true) }
    }
    func waitForNetwork(timeout: TimeInterval) async -> Bool {
        await withCheckedContinuation { continuation in
            let open = lock.withLock {
                if !isOpen { waiters.append(continuation) }
                return isOpen
            }
            if open { continuation.resume(returning: true) }
        }
    }
}

@MainActor
private func makeScheduler(_ store: TaskStore, _ launcher: PlannedLauncher, _ clock: Clock, online: Bool = true) async -> TaskScheduler {
    let scheduler = TaskScheduler(store: store, launcher: launcher, network: FixedNetwork(online: online),
                                  now: { clock.now }, calendar: { clock.calendar })
    await scheduler.start()
    return scheduler
}


@Suite(.serialized) @MainActor
final class TaskRetryChecks {
    private let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("processes-retry-\(UUID().uuidString)")
    private let work: URL
    private var storeIndex = 0

    init() throws {
        work = root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    private func freshStore() -> TaskStore {
        storeIndex += 1
        return TaskStore(directory: root.appendingPathComponent("support-\(storeIndex)"))
    }

    private func task(_ name: String, _ schedule: TaskSchedule, retry: TaskRetryPolicy? = TaskRetryPolicy(count: 3, delayMinutes: 5)) -> TaskDefinition {
        var task = TaskDefinition(name: name, executable: "/bin/echo", arguments: ["hi"], workingDirectory: work.path, schedule: schedule)
        task.retry = retry
        return task
    }

    private func history(_ scheduler: TaskScheduler, _ id: String) -> [RunRecord] { scheduler.runtime(id)?.history ?? [] }

    private func step(_ scheduler: TaskScheduler, _ clock: Clock, to date: Date) async {
        clock.now = date
        await scheduler.evaluate()
        await scheduler.waitUntilIdle()
    }

    /// Failed and could-not-start runs retry count times, delay apart, labelled retry n/N, without consuming the slot.
    @Test func failedRunsRetryWithoutConsumingSlot() async throws {
        // Failed attempts retry up to `count` times, `delayMinutes` apart, without consuming the slot.
        let store = freshStore(), launcher = PlannedLauncher(), clock = Clock(at("2026-12-01 09:00"))
        let scheduler = await makeScheduler(store, launcher, clock)
        let daily = task("Report", .daily(hour: 12, minute: 0))
        try await scheduler.add(daily)
        launcher.then(failed, failed, nil, failed)
        await step(scheduler, clock, to: at("2026-12-01 12:00:01"))
        let first = scheduler.pendingRetry(daily.id)
        expect(first == PendingRetry(at: at("2026-12-01 12:05:01"), attempt: RetryAttempt(number: 1, total: 3)),
               "a failed run plans retry 1/3 five minutes after it ended: \(String(describing: first))")
        expect(scheduler.nextWake == first?.at && scheduler.nextRun(daily.id) == at("2026-12-02 12:00"),
               "the single timer wakes for the retry; the regular next run is unchanged")
        await step(scheduler, clock, to: at("2026-12-01 12:05:00"))
        expect(launcher.requests.count == 1, "no retry before its time")
        await step(scheduler, clock, to: at("2026-12-01 12:05:02"))
        expect(launcher.requests.count == 2 && history(scheduler, daily.id).last?.trigger == .retry
               && history(scheduler, daily.id).last?.retry?.label == "retry 1/3", "retry 1/3 runs at its time")
        expect(scheduler.runtime(daily.id)?.lastDueAt == at("2026-12-01 12:00"), "a retry does not consume or advance the schedule slot")
        await step(scheduler, clock, to: at("2026-12-01 12:10:03"))
        let launchFailure = history(scheduler, daily.id).last
        expect(launchFailure?.status == .launchFailed && launchFailure?.retry?.label == "retry 2/3", "Could not start also earns a retry")
        await step(scheduler, clock, to: at("2026-12-01 12:15:04"))
        expect(history(scheduler, daily.id).last?.retry?.label == "retry 3/3" && scheduler.pendingRetry(daily.id) == nil
               && scheduler.nextWake == at("2026-12-02 12:00"), "after the last retry the timer returns to the schedule")
        let labels = history(scheduler, daily.id).map { $0.retry?.label ?? $0.trigger.rawValue }
        expect(labels == ["scheduled", "retry 1/3", "retry 2/3", "retry 3/3"], "history trigger labels: \(labels)")
        // Success ends the chain.
        launcher.then(failed, RunOutcome(status: .succeeded, exitCode: 0))
        await step(scheduler, clock, to: at("2026-12-02 12:00:01"))
        await step(scheduler, clock, to: at("2026-12-02 12:05:02"))
        expect(history(scheduler, daily.id).last?.status == .succeeded && scheduler.pendingRetry(daily.id) == nil,
               "a successful retry ends the chain")
    }

    /// Timed out, Stopped by you, Interrupted and tasks without a policy never retry.
    @Test func nonRetryableOutcomesNeverRetry() async throws {
        // Timed out, Stopped by you and Interrupted never retry.
        let store = freshStore(), launcher = PlannedLauncher(), clock = Clock(at("2026-12-01 09:00"))
        let scheduler = await makeScheduler(store, launcher, clock)
        let job = task("Hourly", .interval(minutes: 60))
        try await scheduler.add(job)
        launcher.then(RunOutcome(status: .timedOut), RunOutcome(status: .stopped, signal: SIGTERM), RunOutcome(status: .interrupted))
        for hour in 10...12 {
            await step(scheduler, clock, to: at("2026-12-01 \(hour):00:01"))
            expect(scheduler.pendingRetry(job.id) == nil, "\(String(describing: history(scheduler, job.id).last?.status)) does not retry")
        }
        var withoutPolicy = job
        withoutPolicy.retry = nil
        try await scheduler.update(withoutPolicy, original: try #require(scheduler.tasks.first { $0.id == job.id }))
        launcher.then(failed)
        await step(scheduler, clock, to: at("2026-12-01 13:00:01"))
        expect(history(scheduler, job.id).last?.status == .failed && scheduler.pendingRetry(job.id) == nil, "no policy, no retry")
    }

    /// A regular slot that comes due (run or skipped) supersedes a pending retry.
    @Test func regularSlotSupersedesRetry() async throws {
        // A regular slot that comes due supersedes a pending retry.
        let store = freshStore(), launcher = PlannedLauncher(), clock = Clock(at("2026-12-01 10:00"))
        let scheduler = await makeScheduler(store, launcher, clock)
        let job = task("Every 10", .interval(minutes: 10), retry: TaskRetryPolicy(count: 2, delayMinutes: 30))
        try await scheduler.add(job)
        launcher.then(failed)
        await step(scheduler, clock, to: at("2026-12-01 10:10:01"))
        expect(scheduler.pendingRetry(job.id)?.at == at("2026-12-01 10:40:01") && scheduler.nextWake == at("2026-12-01 10:20"),
               "the timer keeps the sooner regular slot")
        await step(scheduler, clock, to: at("2026-12-01 10:20:01"))
        expect(launcher.requests.count == 2 && history(scheduler, job.id).last?.trigger == .scheduled && scheduler.pendingRetry(job.id) == nil,
               "the regular run replaced the retry")
        // A slot skipped by the catch-up limit supersedes it too.
        var limited = task("Limited", .daily(hour: 12, minute: 0), retry: TaskRetryPolicy(count: 1, delayMinutes: 60))
        limited.catchUpLimitHours = 1
        try await scheduler.setEnabled(try #require(scheduler.tasks.first { $0.id == job.id }), false)
        try await scheduler.add(limited)
        launcher.then(failed)
        await step(scheduler, clock, to: at("2026-12-01 12:00:01"))
        expect(scheduler.pendingRetry(limited.id) != nil, "retry pending")
        await step(scheduler, clock, to: at("2026-12-02 14:00"))
        expect(history(scheduler, limited.id).last?.status == .skipped && scheduler.pendingRetry(limited.id) == nil,
               "a due slot skipped by the catch-up limit also drops the retry")
    }

    /// Run now, disabling and editing the command cancel a pending retry; a rename keeps it.
    @Test func runNowDisableAndEditCancelRetry() async throws {
        // Run now, disabling and editing the command cancel; other edits keep it.
        let store = freshStore(), launcher = PlannedLauncher(), clock = Clock(at("2026-12-01 09:00"))
        let scheduler = await makeScheduler(store, launcher, clock)
        let job = task("Cancel", .daily(hour: 12, minute: 0))
        try await scheduler.add(job)
        func failNow() async throws {
            launcher.then(failed)
            try await scheduler.runNow(job.id)
            await scheduler.waitUntilIdle()
            expect(scheduler.pendingRetry(job.id)?.attempt.number == 1, "a failed attempt planned a retry")
        }
        try await failNow()
        launcher.then(RunOutcome(status: .succeeded, exitCode: 0))
        try await scheduler.runNow(job.id)
        await scheduler.waitUntilIdle()
        expect(scheduler.pendingRetry(job.id) == nil && history(scheduler, job.id).last?.trigger == .manual, "Run now cancels the retry")

        try await failNow()
        var renamed = try #require(scheduler.tasks.first { $0.id == job.id })
        renamed.name = "Renamed"
        try await scheduler.update(renamed, original: try #require(scheduler.tasks.first { $0.id == job.id }))
        expect(scheduler.pendingRetry(job.id) != nil, "renaming keeps the retry")
        var edited = try #require(scheduler.tasks.first { $0.id == job.id })
        edited.arguments = ["changed"]
        try await scheduler.update(edited, original: try #require(scheduler.tasks.first { $0.id == job.id }))
        expect(scheduler.pendingRetry(job.id) == nil && scheduler.runtime(job.id)?.pendingRetry == nil, "editing the command cancels the retry")

        try await failNow()
        try await scheduler.setEnabled(try #require(scheduler.tasks.first { $0.id == job.id }), false)
        expect(scheduler.runtime(job.id)?.pendingRetry == nil, "disabling cancels the retry")
        try await scheduler.setEnabled(try #require(scheduler.tasks.first { $0.id == job.id }), true)
        expect(scheduler.pendingRetry(job.id) == nil, "re-enabling does not bring it back")
    }

    /// A pending retry persists in state.json, survives restart, and runs once on launch unless a regular slot is due; --list-tasks and --add-task carry retry and alignToClock.
    @Test func pendingRetryPersistsAcrossRestart() async throws {
        // Persistence: a pending retry survives a restart and runs once if overdue, unless a regular slot is due.
        let store = freshStore(), launcher = PlannedLauncher(), clock = Clock(at("2026-12-01 09:00"))
        let job = task("Persist", .daily(hour: 12, minute: 0))
        do {
            let scheduler = await makeScheduler(store, launcher, clock)
            try await scheduler.add(job)
            launcher.then(failed)
            await step(scheduler, clock, to: at("2026-12-01 12:00:01"))
            await scheduler.reloadFromDisk()
        }
        let saved = try store.loadState().file.tasks[job.id]?.pendingRetry
        expect(saved == PendingRetry(at: at("2026-12-01 12:05:01"), attempt: RetryAttempt(number: 1, total: 3)), "state.json holds the retry")
        let listed = try TaskCLI.list(TaskCLI.Environment(store: store, now: { clock.now }, calendar: clock.calendar))
        let entry = try #require((try JSONSerialization.jsonObject(with: Data(listed.utf8)) as? [[String: Any]])?.first)
        let pending = entry["pendingRetry"] as? [String: Any]
        expect(pending?["attempt"] as? Int == 1 && pending?["of"] as? Int == 3 && (pending?["at"] as? String).flatMap(ISO8601DateFormatter().date(from:)) == at("2026-12-01 12:05:01")
               && (entry["retry"] as? [String: Int]) == ["count": 3, "delayMinutes": 5]
               && (entry["lastRun"] as? [String: Any])?["status"] as? String == "failed", "--list-tasks exposes the pending retry: \(listed)")
        let added = TaskCLI.run(["ProcessesMenu", "--add-task", "-"], environment: TaskCLI.Environment(store: store, readInput: { _ in
            Data(#"{"id":"cli","name":"CLI","executable":"/bin/echo","workingDirectory":"/tmp","schedule":{"interval":{"minutes":15,"alignToClock":true}},"retry":{"count":2,"delayMinutes":10}}"#.utf8)
        }))
        let stored = store.loadConfig(readOnly: true)
        guard case .loaded(let config) = stored, let cliTask = config.tasks.first(where: { $0.id == "cli" }) else { Issue.record("--add-task saved"); return }
        expect(added.code == 0 && cliTask.schedule == .interval(minutes: 15, alignToClock: true) && cliTask.retry == TaskRetryPolicy(count: 2, delayMinutes: 10)
               && added.output.contains("Every 15 min (on the clock)"), "--add-task accepts alignToClock and retry: \(added.output)")
        let refused = TaskCLI.run(["ProcessesMenu", "--add-task", "-"], environment: TaskCLI.Environment(store: store, readInput: { _ in
            Data(#"{"name":"Odd","executable":"/bin/echo","workingDirectory":"/tmp","schedule":{"interval":{"minutes":7,"alignToClock":true}},"retry":{"count":9,"delayMinutes":10}}"#.utf8)
        }))
        expect(refused.code != 0 && refused.output.contains("divides 24 hours") && refused.output.contains("1–5 times"), "invalid values are refused: \(refused.output)")
        _ = TaskCLI.run(["ProcessesMenu", "--remove-task", "cli"], environment: TaskCLI.Environment(store: store))
        clock.now = at("2026-12-01 12:03")
        let early = await makeScheduler(store, launcher, clock)
        await early.waitUntilIdle()
        expect(launcher.requests.count == 1 && early.nextWake == at("2026-12-01 12:05:01"), "a restart before the retry re-arms it")
        clock.now = at("2026-12-01 18:00")
        let late = await makeScheduler(store, launcher, clock)
        await late.waitUntilIdle()
        await late.evaluate(); await late.waitUntilIdle()
        expect(launcher.requests.count == 2 && history(late, job.id).last?.retry?.number == 1, "an overdue retry runs once on launch")
        _ = early
    }

    /// A pending retry persists in state.json, survives restart, and runs once on launch unless a regular slot is due; --list-tasks and --add-task carry retry and alignToClock.
    @Test func regularSlotDueAtLaunchDropsRetry() async throws {
        let store = freshStore(), launcher = PlannedLauncher(), clock = Clock(at("2026-12-01 09:00"))
        let job = task("Superseded at launch", .daily(hour: 12, minute: 0))
        do {
            let scheduler = await makeScheduler(store, launcher, clock)
            try await scheduler.add(job)
            launcher.then(failed)
            await step(scheduler, clock, to: at("2026-12-01 12:00:01"))
        }
        clock.now = at("2026-12-02 13:00")
        let restarted = await makeScheduler(store, launcher, clock)
        await restarted.waitUntilIdle()
        await restarted.evaluate(); await restarted.waitUntilIdle()
        expect(launcher.requests.count == 2 && history(restarted, job.id).last?.trigger == .catchUp && restarted.pendingRetry(job.id) == nil,
               "when the next regular slot is already due at launch, it runs and the retry is dropped")
    }

    /// An AC-only task drops a retry that falls due on battery.
    @Test func acOnlyTaskDropsRetryOnBattery() async throws {
        // An AC-only task drops a retry that falls due on battery, as it skips a slot.
        let store = freshStore(), launcher = PlannedLauncher(), clock = Clock(at("2026-12-01 09:00")), power = SwitchablePower()
        let scheduler = TaskScheduler(store: store, launcher: launcher, network: FixedNetwork(online: true),
                                      now: { clock.now }, calendar: { clock.calendar }, power: power)
        await scheduler.start()
        var job = task("AC only", .daily(hour: 12, minute: 0))
        job.onlyOnACPower = true
        try await scheduler.add(job)
        launcher.then(failed)
        await step(scheduler, clock, to: at("2026-12-01 12:00:01"))
        expect(scheduler.pendingRetry(job.id) != nil, "retry pending on AC")
        power.onBattery = true
        await step(scheduler, clock, to: at("2026-12-01 12:06"))
        expect(launcher.requests.count == 1 && scheduler.pendingRetry(job.id) == nil, "the retry is dropped on battery, not run")
    }

    /// Retries wait for the network when the task needs it.
    @Test func retriesWaitForNetwork() async throws {
        // Retries respect needsNetwork.
        let store = freshStore(), launcher = PlannedLauncher(), clock = Clock(at("2026-12-01 09:00"))
        let scheduler = await makeScheduler(store, launcher, clock, online: false)
        var job = task("Network", .daily(hour: 12, minute: 0))
        job.needsNetwork = true
        try await scheduler.add(job)
        launcher.then(failed)
        await step(scheduler, clock, to: at("2026-12-01 12:00:01"))
        await step(scheduler, clock, to: at("2026-12-01 12:06"))
        let requests = launcher.requests
        expect(requests.count == 2 && requests[1].notes.contains { $0.contains("no network") }, "a retry waits for the network like any run")
    }

    /// TASK-R8-4: changing the Keychain references drops a pending retry, like a command or environment edit.
    @Test func keychainChangeDropsPendingRetry() async throws {
        let store = freshStore(), launcher = PlannedLauncher(), clock = Clock(at("2026-12-01 09:00"))
        let scheduler = await makeScheduler(store, launcher, clock)
        var job = task("Secrets", .daily(hour: 12, minute: 0))
        job.keychainEnvironment = ["API_TOKEN": KeychainRef(service: "svc", account: "me")]
        try await scheduler.add(job)
        launcher.then(nil)
        await step(scheduler, clock, to: at("2026-12-01 12:00:01"))
        expect(scheduler.pendingRetry(job.id) != nil, "a failed attempt planned a retry")
        var edited = try #require(scheduler.tasks.first { $0.id == job.id })
        edited.keychainEnvironment = ["API_TOKEN": KeychainRef(service: "svc", account: "other")]
        try await scheduler.update(edited, original: try #require(scheduler.tasks.first { $0.id == job.id }))
        expect(scheduler.runtime(job.id)?.pendingRetry == nil, "a changed Keychain account drops the retry")
    }

    /// TASK-R8-4: a lower retry count recomputes the total of a pending retry; one it no longer covers is dropped.
    @Test func retryCountChangeRecomputesPendingTotal() async throws {
        let store = freshStore(), launcher = PlannedLauncher(), clock = Clock(at("2026-12-01 09:00"))
        let scheduler = await makeScheduler(store, launcher, clock)
        let job = task("Count", .daily(hour: 12, minute: 0))
        try await scheduler.add(job)
        launcher.then(failed, failed)
        await step(scheduler, clock, to: at("2026-12-01 12:00:01"))
        expect(scheduler.pendingRetry(job.id)?.attempt.label == "retry 1/3", "retry 1/3 pending")
        var fewer = try #require(scheduler.tasks.first { $0.id == job.id })
        fewer.retry = TaskRetryPolicy(count: 2, delayMinutes: 5)
        try await scheduler.update(fewer, original: try #require(scheduler.tasks.first { $0.id == job.id }))
        expect(scheduler.pendingRetry(job.id)?.attempt.label == "retry 1/2" && scheduler.runtime(job.id)?.pendingRetry?.attempt.total == 2,
               "3 → 2 retries: the pending retry becomes 1/2: \(String(describing: scheduler.runtime(job.id)?.pendingRetry))")
        await step(scheduler, clock, to: at("2026-12-01 12:05:02"))
        expect(history(scheduler, job.id).last?.retry?.label == "retry 1/2" && scheduler.pendingRetry(job.id)?.attempt.label == "retry 2/2",
               "the retry runs as 1/2 and plans 2/2")
        var one = try #require(scheduler.tasks.first { $0.id == job.id })
        one.retry = TaskRetryPolicy(count: 1, delayMinutes: 5)
        try await scheduler.update(one, original: try #require(scheduler.tasks.first { $0.id == job.id }))
        expect(scheduler.runtime(job.id)?.pendingRetry == nil, "2 → 1 retries: retry 2 is no longer covered and is dropped")
    }

    /// TASK-R8-4: a retry claimed and waiting for the network survives a schedule edit, as a not-yet-due retry does.
    @Test func claimedRetrySurvivesScheduleEdit() async throws {
        let store = freshStore(), launcher = PlannedLauncher(), clock = Clock(at("2026-12-01 09:00")), network = GatedNetwork()
        let scheduler = TaskScheduler(store: store, launcher: launcher, network: network, now: { clock.now }, calendar: { clock.calendar })
        await scheduler.start()
        var job = task("Claimed", .daily(hour: 12, minute: 0))
        job.needsNetwork = true
        try await scheduler.add(job)
        launcher.then(failed)
        await step(scheduler, clock, to: at("2026-12-01 12:00:01"))
        expect(scheduler.pendingRetry(job.id) != nil, "retry pending")
        network.close()
        clock.now = at("2026-12-01 12:05:02")
        await scheduler.evaluate()
        expect(scheduler.runtime(job.id)?.current?.trigger == .retry, "the retry is claimed and waits for the network")
        var moved = try #require(scheduler.tasks.first { $0.id == job.id })
        moved.schedule = .daily(hour: 13, minute: 0)
        try await scheduler.update(moved, original: try #require(scheduler.tasks.first { $0.id == job.id }))
        expect(scheduler.runtime(job.id)?.current?.trigger == .retry, "a schedule edit keeps the claimed retry")
        network.open()
        await scheduler.waitUntilIdle()
        let last = history(scheduler, job.id).last
        expect(launcher.requests.count == 2 && last?.trigger == .retry && last?.status == .succeeded,
               "the claimed retry ran after the edit: \(String(describing: last))")
    }

    /// TASK-R8-4: a Stop that races a non-zero exit ends Failed but plans no retry.
    @Test func userStopRacingFailureEarnsNoRetry() async throws {
        let store = freshStore(), clock = Clock(at("2026-12-01 09:00"))
        let scheduler = TaskScheduler(store: store, launcher: RacingStopLauncher(), network: FixedNetwork(online: true),
                                      now: { clock.now }, calendar: { clock.calendar })
        await scheduler.start()
        let job = task("Raced", .daily(hour: 12, minute: 0))
        try await scheduler.add(job)
        try await scheduler.runNow(job.id)
        for _ in 0..<500 where scheduler.tail(job.id) == nil {
            await scheduler.evaluate()
            try await Task.sleep(for: .milliseconds(10))
        }
        try await scheduler.stop(job.id)
        await scheduler.waitUntilIdle()
        expect(history(scheduler, job.id).last?.status == .failed, "the exit raced the stop and the run ended Failed")
        expect(scheduler.runtime(job.id)?.pendingRetry == nil, "a run the person stopped is never retried")
    }
}

import Foundation
import Darwin

// The scheduler under a fake clock and a fake launcher: sleep, shutdown, crashes, DST, time zones, overlaps.
// No process is started here; TaskRunnerChecks covers real runs.

func expect(_ condition: Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
    if !condition { fatalError("FAIL: \(message)", file: file, line: line) }
}

func zoned(_ zone: String) -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: zone)!
    return calendar
}

func at(_ text: String, _ zone: String = "Europe/Berlin") -> Date {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: zone)!
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return formatter.date(from: text.count == 16 ? text + ":00" : text)!
}

final class FakeRun: RunningTask, @unchecked Sendable {
    let pid: pid_t
    let pidStartSeconds: UInt64 = 1_000
    let pidStartMicroseconds: UInt64 = 7
    private let auto: RunOutcome?
    private let onResume: (@Sendable (pid_t) -> Void)?
    private let lock = NSLock()
    private var didResume = false
    private var didAbort = false
    private var delayedStop = false
    private var outcome: RunOutcome?
    private var waiters: [CheckedContinuation<RunOutcome, Never>] = []
    var endedAt: Date? { lock.withLock { outcome?.endedAt } }
    var resumed: Bool { lock.withLock { didResume } }
    var aborted: Bool { lock.withLock { didAbort } }
    var deferStop: Bool {
        get { lock.withLock { delayedStop } }
        set { lock.withLock { delayedStop = newValue } }
    }

    init(pid: pid_t, auto: RunOutcome?, onResume: (@Sendable (pid_t) -> Void)? = nil) {
        self.pid = pid
        self.auto = auto
        self.onResume = onResume
    }
    func tail(_ count: Int) -> [String] { ["fake output"] }
    func resume() {
        onResume?(pid)
        lock.withLock { didResume = true }
        if let auto { finish(auto) }
    }
    func abortBeforeResume() {
        lock.withLock { didAbort = true }
        finish(RunOutcome(status: .launchFailed))
    }
    func stop() { if !deferStop { finish(RunOutcome(status: .stopped, signal: SIGTERM)) } }
    func finish(_ value: RunOutcome) {
        let ready = lock.withLock { () -> [CheckedContinuation<RunOutcome, Never>] in
            guard outcome == nil else { return [] }
            outcome = value
            let ready = waiters
            waiters.removeAll()
            return ready
        }
        ready.forEach { $0.resume(returning: value) }
    }
    func waitForExit() async -> RunOutcome {
        await withCheckedContinuation { continuation in
            let completed = lock.withLock {
                if outcome == nil { waiters.append(continuation) }
                return outcome
            }
            if let completed { continuation.resume(returning: completed) }
        }
    }
}

final class FakeLauncher: TaskLauncher, @unchecked Sendable {
    private let lock = NSLock()
    private var submitted: [LaunchRequest] = []
    private var handles: [FakeRun] = []
    private var recovered: [pid_t] = []
    private var adoptionTimeouts: [TimeInterval] = []
    private var settings = Settings()

    private struct Settings {
        var auto: RunOutcome? = RunOutcome(status: .succeeded, exitCode: 0)
        var failLaunch = false
        var suspendedPIDs: Set<pid_t> = []
        var adoptable: FakeRun?
        var afterSpawn: (@Sendable (LaunchRequest) throws -> Void)?
        var onResume: (@Sendable (pid_t) -> Void)?
    }

    var requests: [LaunchRequest] { lock.withLock { submitted } }
    var runs: [FakeRun] { lock.withLock { handles } }
    var adopted: [pid_t] { lock.withLock { recovered } }
    var remainingTimeouts: [TimeInterval] { lock.withLock { adoptionTimeouts } }

    var auto: RunOutcome? {
        get { lock.withLock { settings.auto } }
        set { lock.withLock { settings.auto = newValue } }
    }
    var failLaunch: Bool {
        get { lock.withLock { settings.failLaunch } }
        set { lock.withLock { settings.failLaunch = newValue } }
    }
    var suspendedPIDs: Set<pid_t> {
        get { lock.withLock { settings.suspendedPIDs } }
        set { lock.withLock { settings.suspendedPIDs = newValue } }
    }
    var adoptable: FakeRun? {
        get { lock.withLock { settings.adoptable } }
        set { lock.withLock { settings.adoptable = newValue } }
    }
    var afterSpawn: (@Sendable (LaunchRequest) throws -> Void)? {
        get { lock.withLock { settings.afterSpawn } }
        set { lock.withLock { settings.afterSpawn = newValue } }
    }

    var onResume: (@Sendable (pid_t) -> Void)? {
        get { lock.withLock { settings.onResume } }
        set { lock.withLock { settings.onResume = newValue } }
    }

    func launch(_ request: LaunchRequest) throws -> any RunningTask {
        let (run, afterSpawn) = try lock.withLock {
            if settings.failLaunch { throw LaunchFailure(message: "“tool” was not found in PATH.") }
            submitted.append(request)
            let run = FakeRun(pid: pid_t(40_000 + submitted.count), auto: settings.auto, onResume: settings.onResume)
            handles.append(run)
            return (run, settings.afterSpawn)
        }
        try afterSpawn?(request)
        return run
    }
    func adopt(pid: pid_t, seconds: UInt64, microseconds: UInt64, timeout: TimeInterval, logURL: URL?, marker: String?) -> (any RunningTask)? {
        lock.withLock {
            recovered.append(pid)
            adoptionTimeouts.append(timeout)
            return settings.suspendedPIDs.contains(pid) ? nil : settings.adoptable
        }
    }
}

final class StateWrites: @unchecked Sendable {
    struct Entry {
        let claims: Int
        let pids: Set<pid_t>
        let startedPIDs: Set<pid_t>
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    var writes: [Entry] { lock.withLock { entries } }
    func reset() { lock.withLock { entries.removeAll() } }

    func save(_ store: TaskStore, _ file: TaskStateFile) throws {
        expect(!Thread.isMainThread, "state encoding and fsync run on the task queue")
        try store.save(file)
        let claims = file.tasks.values.compactMap(\.current)
        lock.withLock {
            entries.append(Entry(claims: claims.count, pids: Set(claims.compactMap(\.pid)),
                                 startedPIDs: Set(claims.filter { $0.startedAt != nil }.compactMap(\.pid))))
        }
    }
}

final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false
    func take() -> Bool {
        lock.withLock {
            guard !used else { return false }
            used = true
            return true
        }
    }
}

struct FakeNetwork: NetworkWaiter {
    let online: Bool
    func waitForNetwork(timeout: TimeInterval) async -> Bool { online }
}

actor HeldNetwork: NetworkWaiter {
    private var waits: [CheckedContinuation<Bool, Never>] = []
    var count: Int { waits.count }

    func waitForNetwork(timeout: TimeInterval) async -> Bool {
        await withCheckedContinuation { waits.append($0) }
    }

    func allowFirst(online: Bool = true) { waits.removeFirst().resume(returning: online) }
}

final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date
    private var zone = zoned("Europe/Berlin")

    var now: Date {
        get { lock.withLock { date } }
        set { lock.withLock { date = newValue } }
    }
    var calendar: Calendar {
        get { lock.withLock { zone } }
        set { lock.withLock { zone = newValue } }
    }
    init(_ now: Date) { date = now }
}

@MainActor
func settle() async {
    for _ in 0..<5 {
        for _ in 0..<50 { await Task.yield() }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
}

@MainActor
func waitFor(_ message: String, timeout: Duration = .seconds(5), until condition: () async -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while !(await condition()) && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
    }
    let met = await condition()
    expect(met, message)
}

final class PreviewReads: @unchecked Sendable {
    let release = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var opened: [String] = []
    var paths: [String] { lock.withLock { opened } }

    func read(_ store: TaskStore, path: String, lines: Int?) -> TaskStore.LogPreview {
        let first = lock.withLock {
            opened.append(path)
            return opened.count == 1
        }
        if first {
            expect(release.wait(timeout: .now() + .seconds(10)) == .success, "the preview fixture was released")
        }
        return store.previewLog(at: path, lines: lines)
    }
}

@MainActor
func makeScheduler(_ store: TaskStore, _ launcher: FakeLauncher, _ clock: Clock, online: Bool = true) async -> TaskScheduler {
    let scheduler = TaskScheduler(store: store, launcher: launcher, network: FakeNetwork(online: online),
                                  now: { clock.now }, calendar: { clock.calendar })
    await scheduler.start()
    return scheduler
}

func holdConfigLock(_ store: TaskStore) -> Int32 {
    let path = store.directory.appendingPathComponent(".tasks.lock").path
    let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    expect(fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0, "an independent owner holds the config lock")
    return fd
}

@main
enum TaskSchedulerChecks {
    @MainActor
    static func main() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("processes-scheduler-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let work = root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        var storeIndex = 0
        func freshStore() -> TaskStore {
            storeIndex += 1
            return TaskStore(directory: root.appendingPathComponent("support-\(storeIndex)"))
        }
        func task(_ name: String, _ schedule: TaskSchedule) -> TaskDefinition {
            TaskDefinition(name: name, executable: "/bin/echo", arguments: ["hi"], workingDirectory: work.path, schedule: schedule)
        }
        func history(_ scheduler: TaskScheduler, _ id: String) -> [RunRecord] { scheduler.runtime(id)?.history ?? [] }
        func waitForStart(_ scheduler: TaskScheduler, _ id: String) async throws {
            try await waitFor("the run has a committed release time") { scheduler.runtime(id)?.current?.startedAt != nil }
        }

        // 1. Sleep through several slots: one catch-up on wake, then the normal schedule.
        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-03-01 09:00"))
            let scheduler = await makeScheduler(store, launcher, clock)
            let daily = task("Daily", .daily(hour: 12, minute: 0))
            try await scheduler.add(daily)
            expect(scheduler.nextWake == at("2026-03-01 12:00"), "timer armed for the first slot")
            clock.now = at("2026-03-01 12:00:01")
            await scheduler.evaluate(); await scheduler.waitUntilIdle()
            expect(launcher.requests.count == 1 && history(scheduler, daily.id).last?.trigger == .scheduled, "on-time run")
            clock.now = at("2026-03-04 08:00") // slept through 2nd and 3rd
            await scheduler.evaluate(); await scheduler.waitUntilIdle()
            await scheduler.evaluate(); await scheduler.waitUntilIdle()
            expect(launcher.requests.count == 2, "several missed slots run exactly once after wake (got \(launcher.requests.count))")
            expect(history(scheduler, daily.id).last?.trigger == .catchUp, "marked as catch-up")
            expect(scheduler.runtime(daily.id)?.lastDueAt == at("2026-03-03 12:00"), "records when it should have fired")
            expect(scheduler.nextWake == at("2026-03-04 12:00"), "then the normal schedule")
            expect(launcher.runs.allSatisfy(\.resumed), "every run is resumed after its PID is saved")

            // 2. Shutdown / app not running: a new instance reading the same files catches up once.
            clock.now = at("2026-03-07 10:00")
            let restarted = await makeScheduler(store, launcher, clock)
            await restarted.waitUntilIdle()
            expect(launcher.requests.count == 3, "catch-up after the app was not running")
            let again = await makeScheduler(store, launcher, clock)
            await again.waitUntilIdle()
            expect(launcher.requests.count == 3, "a further restart does not repeat the run")
            _ = restarted; _ = again
        }

        // 3. Catch-up limit.
        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-03-01 09:00"))
            let scheduler = await makeScheduler(store, launcher, clock)
            var limited = task("Limited", .daily(hour: 12, minute: 0))
            limited.catchUpLimitHours = 2
            try await scheduler.add(limited)
            clock.now = at("2026-03-01 18:00")
            await scheduler.evaluate(); await scheduler.waitUntilIdle()
            expect(launcher.requests.isEmpty && history(scheduler, limited.id).last?.status == .skipped, "too late: skipped, not run")
            expect(scheduler.status(limited.id) == .finished(history(scheduler, limited.id).last!), "skipped is shown")
        }

        // 4. DST in Berlin: exactly one run per day across spring forward and fall back.
        for (start, days, expectedFirst) in [("2026-03-28 00:00", 3, "2026-03-29 03:00"), ("2026-10-24 00:00", 3, "2026-10-25 02:30 CEST")] {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at(start))
            let scheduler = await makeScheduler(store, launcher, clock)
            let night = task("Night", .daily(hour: 2, minute: 30))
            try await scheduler.add(night)
            let end = clock.now.addingTimeInterval(Double(days) * 86_400)
            while clock.now < end {
                clock.now = clock.now.addingTimeInterval(10 * 60)
                await scheduler.evaluate()
                if scheduler.isActive(night.id) { await scheduler.waitUntilIdle() }
            }
            expect(launcher.requests.count == days, "one run per day across DST from \(start), got \(launcher.requests.count)")
            let slots = history(scheduler, night.id).compactMap(\.slot)
            // 02:30 happens twice on 25 Oct; the first one is 00:30 UTC.
            let expected = expectedFirst.hasSuffix("CEST") ? at("2026-10-25 00:30", "UTC") : at(expectedFirst)
            expect(slots.contains(expected), "DST day slot \(expectedFirst) in \(slots)")
        }

        // 5. Time zone change: wall-clock time follows the new zone without an extra run.
        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 09:00"))
            let scheduler = await makeScheduler(store, launcher, clock)
            let noon = task("Noon", .daily(hour: 12, minute: 0))
            try await scheduler.add(noon)
            clock.now = at("2026-12-01 12:00:30")
            await scheduler.evaluate()
            await scheduler.waitUntilIdle()
            clock.calendar = zoned("Asia/Tokyo")
            clock.now = at("2026-12-01 13:00") // 21:00 in Tokyo
            await scheduler.evaluate()
            await scheduler.waitUntilIdle()
            expect(launcher.requests.count == 1, "moving east does not repeat today's run")
            expect(scheduler.nextWake == at("2026-12-02 12:00", "Asia/Tokyo"), "next run at 12:00 Tokyo time")
            clock.calendar = zoned("America/New_York")
            clock.now = at("2026-12-02 08:00", "America/New_York") // missed Tokyo noon while flying west
            await scheduler.evaluate()
            await scheduler.waitUntilIdle()
            expect(launcher.requests.count == 2, "a slot missed during the zone change runs once")
            expect(scheduler.nextWake == at("2026-12-02 12:00", "America/New_York"), "then local noon in the new zone")
        }

        // 6. Run longer than its interval: no overlap, passed slots are recorded as skipped.
        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 10:00"))
            launcher.auto = nil
            let scheduler = await makeScheduler(store, launcher, clock)
            let every10 = task("Every 10", .interval(minutes: 10))
            try await scheduler.add(every10)
            clock.now = clock.now.addingTimeInterval(10 * 60 + 1)
            await scheduler.evaluate(); try await waitForStart(scheduler, every10.id)
            expect(launcher.requests.count == 1, "first interval run")
            do {
                try await scheduler.runNow(every10.id)
                fatalError("a second run was accepted")
            } catch TaskScheduler.EditError.runAlreadyActive {}
            expect(launcher.requests.count == 1, "run now while running is refused")
            for minutes in [20, 30] {
                clock.now = at("2026-12-01 10:00").addingTimeInterval(Double(minutes) * 60 + 1)
                await scheduler.evaluate()
            }
            expect(launcher.requests.count == 1, "no concurrent second run")
            let overlapSkips = history(scheduler, every10.id).filter { $0.status == .skipped }
            expect(overlapSkips.count == 1 && overlapSkips[0].skippedCount == 2 && overlapSkips[0].slot == at("2026-12-01 10:30")
                   && overlapSkips[0].resultLabel == "Skipped ×2", "two slots skipped while running share one record")
            if case .running = scheduler.status(every10.id) {} else { expect(false, "shown as running") }
            clock.now = at("2026-12-01 10:35")
            launcher.runs[0].finish(RunOutcome(status: .succeeded, exitCode: 0)); await scheduler.waitUntilIdle()
            expect(launcher.requests.count == 1, "finishing does not trigger an immediate extra run")
            clock.now = at("2026-12-01 10:40:01")
            await scheduler.evaluate(); try await waitForStart(scheduler, every10.id)
            expect(launcher.requests.count == 2, "schedule resumes at the next slot")
        }

        // TASK-R6-3: a long run coalesces its overlap skips, so earlier failures stay in history and keep the failure dot.
        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 10:00"))
            launcher.auto = RunOutcome(status: .failed, exitCode: 3)
            let scheduler = await makeScheduler(store, launcher, clock)
            let job = task("Long runner", .interval(minutes: 1))
            try await scheduler.add(job)
            clock.now += 61
            await scheduler.evaluate(); await scheduler.waitUntilIdle()
            expect(history(scheduler, job.id).last?.status == .failed, "the first run failed")
            launcher.auto = nil
            clock.now = at("2026-12-01 10:02:01")
            await scheduler.evaluate(); try await waitForStart(scheduler, job.id)
            for minute in 3...(3 + TaskRuntimeState.historyLimit + 20) {
                clock.now = at("2026-12-01 10:00").addingTimeInterval(Double(minute) * 60 + 1)
                await scheduler.evaluate()
            }
            let records = history(scheduler, job.id)
            let skipCount = TaskRuntimeState.historyLimit + 21
            expect(records.map(\.status) == [.failed, .skipped] && records[1].skippedCount == skipCount
                   && records[1].summary == "Skipped \(skipCount) slots while the previous run was in progress.",
                   "overlap skips coalesce into one record: \(records.map(\.status))")
            expect(scheduler.runtime(job.id)?.lastAttempt?.status == .failed && scheduler.failedTaskNames == [job.name],
                   "the failure dot survives a long overlap")
            let disk = try store.loadState().file.tasks[job.id]?.history
            expect(disk?.last?.skippedCount == skipCount, "the count is persisted")
            launcher.runs.last!.finish(RunOutcome(status: .succeeded, exitCode: 0, endedAt: clock.now))
            await scheduler.waitUntilIdle()
            expect(history(scheduler, job.id).map(\.status) == [.failed, .skipped, .succeeded], "the finished run follows the skips")

            // Legacy records without the field still decode; only consecutive overlap skips coalesce.
            let legacy = #"{"id":"a","trigger":"scheduled","startedAt":1800000000,"duration":0,"status":"skipped","summary":"x"}"#
            let decoded = try TaskStore.decoder.decode(RunRecord.self, from: Data(legacy.utf8))
            expect(decoded.skippedCount == nil && decoded.hasValidValues && decoded.resultLabel == "Skipped", "legacy skip decodes")
            var runtime = TaskRuntimeState(anchor: clock.now, history: [decoded])
            runtime.recordSkip(id: "b", slot: clock.now, at: clock.now, reason: RunRecord.overlapReason, overlap: true)
            runtime.recordSkip(id: "c", slot: clock.now + 60, at: clock.now + 60, reason: RunRecord.overlapReason, overlap: true)
            runtime.recordSkip(id: "d", slot: clock.now + 120, at: clock.now + 120, reason: "Overdue", overlap: false)
            expect(runtime.history.map(\.skippedCount) == [nil, 2, nil] && runtime.lastDueAt == clock.now + 120,
                   "only consecutive overlap skips coalesce")
            print("PASS: overlap skips coalesce with a persisted count and never flush the last failure")
        }

        // TASK-R6-4: values loaded from disk use the same validation as save; invalid tasks never run.
        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 10:00"))
            var zeroTimeout = task("Zero timeout", .interval(minutes: 5))
            zeroTimeout.timeoutMinutes = 0
            var zeroCatchUp = task("Zero catch-up", .interval(minutes: 5))
            zeroCatchUp.catchUpLimitHours = 0
            var secretArgument = task("Secret argument", .interval(minutes: 5))
            secretArgument.arguments = ["--token=abc"]
            let valid = task("Valid", .interval(minutes: 5))
            try store.save(TaskConfig(tasks: [zeroTimeout, zeroCatchUp, secretArgument, valid]))
            let scheduler = await makeScheduler(store, launcher, clock)
            expect(scheduler.configError == nil && scheduler.tasks.count == 4, "invalid tasks do not break the whole file")
            for broken in [zeroTimeout, zeroCatchUp, secretArgument] {
                expect(!scheduler.problems(broken.id).isEmpty && scheduler.nextRun(broken.id) == nil,
                       "\(broken.name) is reported and has no next run")
                expect(scheduler.warning?.contains("“\(broken.name)” will not run") == true, "the warning names \(broken.name)")
                do {
                    try await scheduler.runNow(broken.id)
                    fatalError("an invalid task was started manually")
                } catch TaskScheduler.EditError.invalid(let errors) {
                    expect(errors == scheduler.problems(broken.id), "Run now reports the validation errors")
                }
            }
            expect(scheduler.problems(valid.id).isEmpty && scheduler.nextRun(valid.id) != nil, "the valid task is scheduled")
            clock.now += 5 * 60 + 1
            await scheduler.evaluate(); await scheduler.waitUntilIdle()
            expect(launcher.requests.map(\.name) == ["Valid"], "only the valid task runs: \(launcher.requests.map(\.name))")
            expect(history(scheduler, zeroCatchUp.id).isEmpty, "a zero catch-up limit does not record skips")
            let listed = try TaskCLI.list(TaskCLI.Environment(store: store, now: { clock.now }, calendar: clock.calendar))
            let entries = try JSONSerialization.jsonObject(with: Data(listed.utf8)) as! [[String: Any]]
            let zeroEntry = entries.first { $0["id"] as? String == zeroTimeout.id }
            expect((zeroEntry?["problems"] as? [String])?.contains { $0.contains("Timeout") } == true && zeroEntry?["nextRun"] == nil,
                   "--list-tasks reports problems and no nextRun")

            var fixed = scheduler.config
            fixed.tasks[0].timeoutMinutes = 5
            fixed.tasks[3].timeoutMinutes = 0
            _ = try store.modify(now: { clock.now }) { $0 = fixed }
            await scheduler.reloadFromDisk()
            expect(scheduler.problems(zeroTimeout.id).isEmpty && !scheduler.problems(valid.id).isEmpty, "problems follow the file")
            clock.now += 5 * 60
            await scheduler.evaluate(); await scheduler.waitUntilIdle()
            expect(launcher.requests.map(\.name) == ["Valid", "Zero timeout"], "a repaired task runs, a broken one stops")

            // A claim waiting for the network whose definition becomes invalid on disk fails before launch.
            let network = HeldNetwork(), waitLauncher = FakeLauncher(), waitStore = freshStore()
            let waiting = TaskScheduler(store: waitStore, launcher: waitLauncher, network: network,
                                        now: { clock.now }, calendar: { clock.calendar })
            await waiting.start()
            var online = task("Needs network", .interval(minutes: 60))
            online.needsNetwork = true
            try await waiting.add(online)
            try await waiting.runNow(online.id)
            try await waitFor("the run waits for the network") { await network.count == 1 }
            _ = try waitStore.modify(now: { clock.now }) { $0.tasks[0].environment = ["DB_PASSWORD": "x"] }
            await waiting.reloadFromDisk()
            await network.allowFirst()
            await waiting.waitUntilIdle()
            let failure = history(waiting, online.id).last
            expect(waitLauncher.requests.isEmpty && failure?.status == .launchFailed && failure?.summary?.contains("DB_PASSWORD") == true,
                   "a definition invalidated before launch fails with its validation error")
            print("PASS: loaded definitions share save validation; invalid timeouts and catch-up limits are reported, not run")
        }

        // 7. Crash during a run (process gone): recorded as interrupted, never repeated.
        for overlap in [true, false] {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            launcher.auto = nil
            let scheduler = await makeScheduler(store, launcher, clock)
            let job = task("Slot boundary", .interval(minutes: 5))
            try await scheduler.add(job)
            try await scheduler.runNow(job.id); try await waitForStart(scheduler, job.id)
            let slot = at("2026-12-01 11:05")
            clock.now = slot.addingTimeInterval(0.5)
            let exit = slot.addingTimeInterval(overlap ? 0.25 : -0.25)
            launcher.runs[0].finish(RunOutcome(status: .succeeded, endedAt: exit))
            if !overlap { await scheduler.evaluate() } // timer arrives before the completion callback
            if overlap { await scheduler.waitUntilIdle() }
            else {
                try await waitFor("the next slot starts after the previous run exits") {
                    launcher.requests.count == 2 && scheduler.runtime(job.id)?.current?.startedAt != nil
                }
            }
            let skipped = history(scheduler, job.id).contains { $0.slot == slot && $0.status == .skipped }
            expect(skipped == overlap && launcher.requests.count == (overlap ? 1 : 2),
                   "the slot is only skipped when it precedes the leader's exit")
            if !overlap { launcher.runs[1].finish(RunOutcome(status: .succeeded)); await scheduler.waitUntilIdle() }
        }

        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            launcher.auto = nil
            let scheduler = await makeScheduler(store, launcher, clock)
            let job = task("Recreated task", .interval(minutes: 10))
            try await scheduler.add(job)
            try await scheduler.runNow(job.id); try await waitForStart(scheduler, job.id)
            let oldRun = launcher.runs[0]
            oldRun.deferStop = true
            try await scheduler.delete(scheduler.tasks.first { $0.id == job.id }!)
            try await scheduler.add(job)
            try await scheduler.runNow(job.id); try await waitForStart(scheduler, job.id)
            let newRunID = scheduler.runtime(job.id)?.current?.runID
            oldRun.finish(RunOutcome(status: .stopped)); await settle()
            expect(scheduler.isActive(job.id) && newRunID != nil && scheduler.runtime(job.id)?.current?.runID == newRunID
                   && history(scheduler, job.id).isEmpty, "completion of the removed run leaves the replacement run alone")
            launcher.runs[1].finish(RunOutcome(status: .succeeded)); await scheduler.waitUntilIdle()
            expect(history(scheduler, job.id).last?.id == newRunID, "only the replacement run is recorded")
        }

        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            launcher.auto = nil
            let crashed = await makeScheduler(store, launcher, clock)
            let job = task("Job", .daily(hour: 12, minute: 0))
            try await crashed.add(job)
            clock.now = at("2026-12-01 12:00:01")
            await crashed.evaluate(); try await waitForStart(crashed, job.id)
            let saved = try JSONDecoder.processes.decode(TaskStateFile.self, from: Data(contentsOf: store.stateURL))
            expect(saved.tasks[job.id]?.current?.pid == launcher.runs[0].pid, "PID is on disk while the run is going")
            clock.now = at("2026-12-01 12:05")
            let recovered = await makeScheduler(store, launcher, clock)
            await settle()
            expect(launcher.requests.count == 1, "a run that was in progress is not repeated")
            expect(launcher.adopted == [launcher.runs[0].pid], "recovery checks the saved process")
            expect(history(recovered, job.id).last?.status == .interrupted, "and records it as interrupted")
            expect(recovered.failedTaskNames == ["Job"], "an interrupted run counts as a failure for the indicator")
        }

        // 8. Crash during a run (process still alive): adopted and watched to the end.
        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            launcher.auto = nil
            let crashed = await makeScheduler(store, launcher, clock)
            let job = task("Job", .daily(hour: 12, minute: 0))
            try await crashed.add(job)
            clock.now = at("2026-12-01 12:00:01")
            await crashed.evaluate(); try await waitForStart(crashed, job.id)
            let survivor = FakeRun(pid: launcher.runs[0].pid, auto: nil)
            launcher.adoptable = survivor
            let recovered = await makeScheduler(store, launcher, clock)
            await settle()
            if case .running = recovered.status(job.id) {} else { expect(false, "adopted run shown as running") }
            do {
                try await recovered.runNow(job.id)
                fatalError("a second run started beside the adopted one")
            } catch TaskScheduler.EditError.runAlreadyActive {}
            await settle()
            expect(launcher.requests.count == 1, "no second run beside an adopted one")
            let cleanup = "Cleanup incomplete. Inspect the possible survivor in All processes."
            survivor.finish(RunOutcome(status: .interrupted, summary: cleanup))
            await recovered.waitUntilIdle()
            let persisted = try store.loadState().file.tasks[job.id]?.history.last
            expect(persisted?.status == .interrupted && persisted?.summary == cleanup && launcher.requests.count == 1,
                   "adopted run completes once and preserves the cleanup diagnostic in history")
        }

        // 9. A PID-less or stopped claim is interrupted without signalling or replaying it.
        for savedPID in [false, true] {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            let job = task("Job", .daily(hour: 12, minute: 0))
            try store.save(TaskConfig(tasks: [job]))
            var state = TaskRuntimeState(anchor: at("2026-12-01 10:00"))
            state.lastDueAt = at("2026-12-01 12:00")
            state.current = CurrentRun(runID: "lost", slot: at("2026-12-01 12:00"), trigger: .scheduled, claimedAt: at("2026-12-01 12:00:01"))
            if savedPID {
                state.current?.pid = 31_338; state.current?.pidStartSeconds = 5; state.current?.pidStartMicroseconds = 6
                launcher.suspendedPIDs = [31_338]
            }
            try store.save(TaskStateFile(tasks: [job.id: state]))
            clock.now = at("2026-12-01 12:03")
            let scheduler = await makeScheduler(store, launcher, clock)
            await settle()
            expect(launcher.requests.isEmpty, "the ambiguous slot is not replayed")
            expect(launcher.adopted == (savedPID ? [31_338] : []), "recovery only checks a saved process identity")
            expect(history(scheduler, job.id).last?.slot == at("2026-12-01 12:00")
                   && history(scheduler, job.id).last?.status == .interrupted, "the original slot is recorded as interrupted")
            let again = await makeScheduler(store, launcher, clock)
            await settle()
            expect(launcher.requests.isEmpty, "the interrupted slot is not repeated after another restart")
            _ = again
        }

        // 10. Disabling during a run lets it finish; nothing runs afterwards.
        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            launcher.auto = nil
            let scheduler = await makeScheduler(store, launcher, clock)
            let job = task("Job", .interval(minutes: 30))
            try await scheduler.add(job)
            clock.now = at("2026-12-01 11:30:01")
            await scheduler.evaluate(); try await waitForStart(scheduler, job.id)
            try await scheduler.setEnabled(scheduler.tasks.first { $0.id == job.id }!, false)
            if case .running = scheduler.status(job.id) {} else { expect(false, "still running after disable") }
            launcher.runs[0].finish(RunOutcome(status: .succeeded, exitCode: 0)); await scheduler.waitUntilIdle()
            expect(scheduler.status(job.id) == .disabled && history(scheduler, job.id).last?.status == .succeeded, "finished, now disabled")
            clock.now = at("2026-12-01 14:00")
            await scheduler.evaluate(); await settle()
            expect(launcher.requests.count == 1 && scheduler.nextRun(job.id) == nil, "disabled task does not run")
            // Re-enabling does not catch up the disabled period.
            try await scheduler.setEnabled(scheduler.tasks.first { $0.id == job.id }!, true); await settle()
            expect(launcher.requests.count == 1, "enabling starts counting from now")
            try await scheduler.runNow(job.id); try await waitForStart(scheduler, job.id)
            expect(launcher.requests.count == 2 && scheduler.runtime(job.id)?.current?.trigger == .manual, "run now works")
            try await scheduler.stop(job.id); await scheduler.waitUntilIdle()
            expect(history(scheduler, job.id).last?.status == .stopped && history(scheduler, job.id).last?.trigger == .manual && scheduler.failedTaskNames.isEmpty, "stopped by user is not a failure")
        }

        // 11. Broken config: nothing runs, a copy is kept, editing is blocked until reset.
        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            let scheduler = await makeScheduler(store, launcher, clock)
            let job = task("Offline enable", .interval(minutes: 30))
            try await scheduler.add(job)
            func edit(_ command: String, at date: Date) {
                let environment = TaskCLI.Environment(store: store, now: { date })
                let result = TaskCLI.run(["ProcessesMenu", command, job.id], environment: environment)
                expect(result.code == 0, "offline edit succeeded: \(result.output)")
            }
            edit("--disable-task", at: at("2026-12-01 11:05"))
            edit("--enable-task", at: at("2026-12-01 11:45"))
            clock.now = at("2026-12-01 11:50")
            let reopened = await makeScheduler(store, launcher, clock)
            await reopened.waitUntilIdle()
            expect(launcher.requests.isEmpty && reopened.runtime(job.id)?.anchor == at("2026-12-01 11:45")
                   && reopened.nextRun(job.id) == at("2026-12-01 12:15"), "offline enabling starts a new schedule at the edit time")
            clock.now = at("2026-12-01 12:20")
            let later = await makeScheduler(store, launcher, clock)
            await later.waitUntilIdle()
            expect(launcher.requests.count == 1 && history(later, job.id).last?.slot == at("2026-12-01 12:15"),
                   "a missed slot after re-enabling still catches up")
        }

        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:10"))
            let job = task("Repaired", .interval(minutes: 10))
            var runtime = TaskRuntimeState(anchor: at("2026-12-01 11:00"), lastDueAt: clock.now)
            runtime.current = CurrentRun(runID: "unowned", slot: clock.now, trigger: .scheduled, claimedAt: clock.now)
            try store.save(TaskStateFile(tasks: [job.id: runtime]))
            try store.write(Data("{bad".utf8), to: store.configURL)
            let scheduler = await makeScheduler(store, launcher, clock)
            expect(scheduler.configError != nil && scheduler.runtime(job.id)?.current != nil, "startup cannot recover until config is valid")
            try store.save(TaskConfig(tasks: [job]))
            await scheduler.reloadFromDisk()
            expect(scheduler.configError == nil && scheduler.runtime(job.id)?.current == nil
                   && history(scheduler, job.id).last?.status == .interrupted, "repair activates recovery for persisted claims")
            clock.now = at("2026-12-01 11:20")
            await scheduler.evaluate(); await scheduler.waitUntilIdle()
            expect(launcher.requests.count == 1, "future slots run after repairing startup damage")
        }

        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            try store.write(Data("{ \"version\": 1, \"tasks\": [ {\"name\": ".utf8), to: store.configURL)
            let scheduler = await makeScheduler(store, launcher, clock)
            await settle()
            expect(scheduler.configError != nil && launcher.requests.isEmpty && scheduler.nextWake == nil, "damaged config runs nothing")
            expect(scheduler.configError?.backup.map { FileManager.default.fileExists(atPath: $0) } == true, "a copy of the damaged file is kept")
            expect((try? String(contentsOf: store.configURL, encoding: .utf8))?.contains("\"name\"") == true, "the original is not overwritten")
            do { try await scheduler.add(task("New", .interval(minutes: 5))); expect(false, "editing a damaged config must fail") } catch {}
            try await scheduler.resetBrokenConfig(backup: scheduler.configError?.backup)
            try await scheduler.add(task("New", .interval(minutes: 5)))
            expect(scheduler.tasks.count == 1, "reset allows editing again")
            var info = stat()
            stat(store.configURL.path, &info)
            expect(info.st_mode & 0o777 == 0o600, "config is 0600")
            stat(store.directory.path, &info)
            expect(info.st_mode & 0o777 == 0o700, "folder is 0700")
            try store.write(Data("not json".utf8), to: store.stateURL)
            let fresh = await makeScheduler(store, launcher, clock)
            expect(fresh.warning?.contains("damaged") == true && fresh.tasks.count == 1, "damaged state resets with a warning")
        }

        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            let scheduler = await makeScheduler(store, launcher, clock)
            let job = task("New schedule", .interval(minutes: 5))
            try await scheduler.add(job)
            clock.now = at("2026-12-01 11:05")
            await scheduler.evaluate(); await scheduler.waitUntilIdle()
            expect(scheduler.runtime(job.id)?.lastDueAt == clock.now, "old revision consumed its slot")
            clock.now = at("2026-12-01 10:05")
            let original = scheduler.tasks[0]
            var edited = original
            edited.schedule = .interval(minutes: 2)
            try await scheduler.update(edited, original: original)
            expect(scheduler.runtime(job.id)?.lastDueAt == nil && scheduler.nextWake == at("2026-12-01 10:07"),
                   "an old revision's slot does not delay the new schedule after a clock change")
        }

        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            let job = task("Added offline", .interval(minutes: 5))
            var environment = TaskCLI.Environment(store: store, now: { clock.now }, calendar: clock.calendar)
            let input = try TaskStore.encoder.encode(job)
            environment.readInput = { _ in input }
            expect(TaskCLI.run(["ProcessesMenu", "--add-task", "-"], environment: environment).code == 0, "offline add")
            let listing = TaskCLI.run(["ProcessesMenu", "--list-tasks"], environment: environment)
            let rows = try JSONSerialization.jsonObject(with: Data(listing.output.utf8)) as! [[String: Any]]
            let next = (rows.first?["nextRun"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
            expect(next == clock.now.addingTimeInterval(300) && !FileManager.default.fileExists(atPath: store.stateURL.path),
                   "the offline CLI advertises the first slot without creating runtime state")

            let effectiveAt = clock.now
            clock.now += 720
            let scheduler = await makeScheduler(store, launcher, clock)
            await scheduler.waitUntilIdle()
            expect(scheduler.runtime(job.id)?.anchor == effectiveAt && history(scheduler, job.id).last?.trigger == .catchUp
                   && history(scheduler, job.id).last?.slot == effectiveAt.addingTimeInterval(600),
                   "first scheduler startup catches up the latest slot since the offline add")
        }

        // Recreating a CLI id while the app is offline does not inherit its prior state.
        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            let job = task("Old task", .interval(minutes: 30))
            try store.save(TaskConfig(tasks: [job])) // existing definition predates creation IDs
            var runtime = TaskRuntimeState(anchor: clock.now)
            runtime.append(RunRecord(id: "old", slot: nil, trigger: .manual, startedAt: clock.now, duration: 2, status: .failed))
            runtime.current = CurrentRun(runID: "survivor", slot: nil, trigger: .manual, claimedAt: clock.now,
                                         pid: 31_338, pidStartSeconds: 5, pidStartMicroseconds: 6)
            try store.save(TaskStateFile(tasks: [job.id: runtime]))
            var environment = TaskCLI.Environment(store: store, now: { clock.now })
            var replacement = job
            replacement.name = "New task"
            let data = try TaskStore.encoder.encode(replacement)
            environment.readInput = { _ in data }
            expect(TaskCLI.run(["ProcessesMenu", "--remove-task", job.id], environment: environment).code == 0, "old task removed")
            expect(TaskCLI.run(["ProcessesMenu", "--add-task", "-"], environment: environment).code == 0, "same id recreated")
            let listing = TaskCLI.run(["ProcessesMenu", "--list-tasks"], environment: environment)
            let rows = try JSONSerialization.jsonObject(with: Data(listing.output.utf8)) as? [[String: Any]]
            expect(listing.code == 0 && rows?.first?["lastRun"] == nil && rows?.first?["running"] as? Bool == false,
                   "CLI hides runtime for the former task before scheduler startup")
            let scheduler = await makeScheduler(store, launcher, clock)
            expect(launcher.adopted.isEmpty && scheduler.runtime(job.id)?.current == nil && history(scheduler, job.id).isEmpty,
                   "the replacement has fresh runtime and never adopts the old run")
        }

        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            let job = task("Original generation", .interval(minutes: 5))
            let previous = await makeScheduler(store, launcher, clock)
            try await previous.add(job)
            let old = previous.tasks[0]
            let oldLog = store.logDirectory(old.id, creationID: old.creationID).appendingPathComponent("old.log")
            try store.write(Data("old".utf8), to: oldLog)
            _ = try store.modify(now: { clock.now }) { $0.tasks.removeAll() }
            let recreated = try store.modify(now: { clock.now }) { $0.tasks.append(job) }.tasks[0]
            let newLog = store.logDirectory(recreated.id, creationID: recreated.creationID).appendingPathComponent("new.log")
            try store.write(Data("new".utf8), to: newLog)
            let restarted = await makeScheduler(store, launcher, clock)
            expect(restarted.tasks[0].creationID == recreated.creationID && !FileManager.default.fileExists(atPath: oldLog.path)
                   && FileManager.default.fileExists(atPath: newLog.path), "restart cleans the saved old generation without touching its replacement")
        }

        // Decodable but unreasonable runtime values never reach the timer or formatters.
        for damagedAnchor in [true, false] {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            let job = task("Damaged runtime", .interval(minutes: 5))
            try store.save(TaskConfig(tasks: [job]))
            var runtime = TaskRuntimeState(anchor: damagedAnchor ? Date(timeIntervalSince1970: -1e25) : clock.now)
            if !damagedAnchor {
                runtime.append(RunRecord(id: "bad", trigger: .manual, startedAt: clock.now, duration: 1e25, status: .succeeded))
            }
            try store.save(TaskStateFile(tasks: [job.id: runtime]))
            let scheduler = await makeScheduler(store, launcher, clock)
            expect(scheduler.warning?.contains("damaged") == true && scheduler.runtime(job.id)?.history.isEmpty == true,
                   "out-of-range dates or durations are treated as damaged state")
            expect(scheduler.nextWake == clock.now.addingTimeInterval(300), "damaged state cannot re-arm a past slot")
        }

        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            let job = task("Partly damaged", .interval(minutes: 5))
            let other = task("Intact", .interval(minutes: 5))
            try store.save(TaskConfig(tasks: [job, other]))
            let claim = CurrentRun(runID: "live", slot: nil, trigger: .manual, claimedAt: clock.now,
                                   pid: 31_338, pidStartSeconds: 5, pidStartMicroseconds: 6)
            let valid = RunRecord(id: "valid", trigger: .manual, startedAt: clock.now, duration: 2, status: .succeeded)
            var invalid = valid
            invalid.id = "invalid-duration"
            invalid.duration = 1e25
            let runtime = TaskRuntimeState(anchor: clock.now, current: claim, history: [valid, invalid])
            let intact = TaskRuntimeState(anchor: clock.now, history: [valid])
            let encoded = try TaskStore.encoder.encode(TaskStateFile(tasks: [job.id: runtime, other.id: intact]))
            var object = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
            var tasks = object["tasks"] as! [String: Any]
            var entry = tasks[job.id] as! [String: Any]
            entry["history"] = (entry["history"] as! [Any]) + ["invalid record shape"]
            tasks[job.id] = entry
            tasks["malformed-runtime"] = "invalid runtime shape"
            object["tasks"] = tasks
            let damaged = try JSONSerialization.data(withJSONObject: object)
            try store.write(damaged, to: store.stateURL)
            let recovered = try store.loadState(now: clock.now)
            expect(recovered.warning != nil && recovered.file.tasks[job.id]?.history == [valid] && recovered.file.tasks[job.id]?.current == claim
                   && recovered.file.tasks[other.id] == intact, "damage preserves good runs, claims and unrelated state")
            let copy = try FileManager.default.contentsOfDirectory(at: store.directory, includingPropertiesForKeys: nil)
                .first { $0.lastPathComponent.hasPrefix("state.json.damaged-") }!
            try store.write(Data("incorrect backup".utf8), to: copy)
            let scheduler = await makeScheduler(store, launcher, clock)
            let unchanged = try Data(contentsOf: store.stateURL)
            expect(unchanged == damaged && scheduler.warning?.contains("verified") == true
                   && scheduler.nextWake == nil && launcher.adopted.isEmpty, "an unverified backup suspends scheduling and leaves live state in place")
            try FileManager.default.removeItem(at: copy)
            try FileManager.default.createSymbolicLink(at: copy, withDestinationURL: store.stateURL)
            await scheduler.evaluate(retryState: true)
            let afterSymlink = try Data(contentsOf: store.stateURL)
            expect(afterSymlink == damaged && scheduler.warning?.contains("verified") == true && launcher.adopted.isEmpty,
                   "a symlink to the live file is not a backup of the damaged bytes")
            try FileManager.default.removeItem(at: copy)
            await scheduler.evaluate(retryState: true)
            expect(launcher.adopted == [claim.pid!] && history(scheduler, other.id) == [valid],
                   "recovery resumes only after a verified backup and uses the preserved claim")
        }

        // 12. Network: waits, and starts anyway after the timeout with a note.
        for initiallyRequired in [true, false] {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00")), network = HeldNetwork()
            let scheduler = TaskScheduler(store: store, launcher: launcher, network: network, now: { clock.now })
            await scheduler.start()
            var job = task("Fresh network setting", .interval(minutes: 5))
            job.needsNetwork = initiallyRequired
            try await scheduler.add(job)
            _ = try store.modify(now: { clock.now }) { $0.tasks[0].needsNetwork.toggle() }
            clock.now += 300
            await scheduler.evaluate()
            if initiallyRequired { await scheduler.waitUntilIdle() }
            else { try await waitFor("the new network setting starts a wait") { await network.count == 1 } }
            let waits = await network.count
            expect(waits == (initiallyRequired ? 0 : 1) && launcher.requests.count == (initiallyRequired ? 1 : 0),
                   "a due slot reconciles the latest network setting before deciding to wait")
            if !initiallyRequired {
                _ = try store.modify(now: { clock.now }) { $0.tasks[0].arguments = ["after wait"] }
                await network.allowFirst()
                await scheduler.waitUntilIdle()
                expect(launcher.requests.map(\.argv) == [["/bin/echo", "after wait"]],
                       "the launch definition is checked again after the network wait")
            }
        }

        for edit in ["disable", "remove", "reschedule", "command", "manual"] {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00")), network = HeldNetwork()
            let scheduler = TaskScheduler(store: store, launcher: launcher, network: network, now: { clock.now })
            await scheduler.start()
            var job = task("Pending configuration", .interval(minutes: 10))
            job.needsNetwork = true
            try await scheduler.add(job)
            clock.now = clock.now.addingTimeInterval(edit == "manual" ? 1 : 600)
            if edit == "manual" { try await scheduler.runNow(job.id) } else { await scheduler.evaluate() }
            try await waitFor("the claimed run waits for its network") { await network.count == 1 }
            _ = try store.modify(now: { clock.now }) { config in
                switch edit {
                case "disable": config.tasks[0].enabled = false
                case "remove": config.tasks.removeAll()
                case "reschedule": config.tasks[0].schedule = .interval(minutes: 60)
                case "manual":
                    config.tasks[0].enabled = false
                    config.tasks[0].schedule = .interval(minutes: 60)
                    config.tasks[0].arguments = ["updated"]
                default: config.tasks[0].arguments = ["updated"]
                }
            }
            await network.allowFirst()
            await scheduler.waitUntilIdle()
            if edit == "command" || edit == "manual" {
                expect(launcher.requests.map(\.argv) == [["/bin/echo", "updated"]], "pending run uses latest argv")
            } else {
                expect(launcher.requests.isEmpty && !scheduler.isActive(job.id), "stale scheduled claim cannot launch after \(edit)")
            }
        }

        do {
            let composed = "\u{00E9}", decomposed = "e\u{0301}"
            expect(composed == decomposed && !composed.hasSameUTF8(as: decomposed), "fixture strings differ only in encoding")
            var shown = task("Exact execution bytes", .interval(minutes: 60))
            shown.executable = "/tool-" + composed
            shown.arguments = [composed]
            shown.script = "echo " + composed
            shown.workingDirectory = "/tmp/folder-" + composed
            shown.path = "/path-" + composed
            shown.environment = ["NAME_" + composed: composed]
            let preview = TaskRunPreview(task: shown, argv: [shown.executable] + shown.arguments)
            let changes: [(String, (inout TaskDefinition) -> Void)] = [
                ("executable", { $0.executable = "/tool-" + decomposed }),
                ("argv", { $0.arguments = [decomposed] }),
                ("shell text", { $0.script = "echo " + decomposed }),
                ("folder", { $0.workingDirectory = "/tmp/folder-" + decomposed }),
                ("PATH", { $0.path = "/path-" + decomposed }),
                ("environment name", { $0.environment = ["NAME_" + decomposed: composed] }),
                ("environment value", { $0.environment = ["NAME_" + composed: decomposed] })
            ]
            for (label, edit) in changes {
                var changed = shown
                edit(&changed)
                expect(TaskConfig(tasks: [changed]) != TaskConfig(tasks: [shown]) &&
                       !preview.matchesExecutionInputs(of: changed) &&
                       changed.applyingEditorChanges(since: shown, to: shown) == changed,
                       "definition snapshot, editor merge, and Run approval compare \(label) by bytes")
            }
            print("PASS: task config, editor merge, and Run compare OS inputs by UTF-8 bytes")
        }

        // A UI click authorizes the execution settings shown even while its claim waits for preflight.
        for input in ["argv", "PATH", "folder", "environment"] {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00")), network = HeldNetwork()
            let scheduler = TaskScheduler(store: store, launcher: launcher, network: network, now: { clock.now })
            await scheduler.start()
            var job = task("Preview awaiting network", .interval(minutes: 60))
            job.needsNetwork = true
            try await scheduler.add(job)
            let original = scheduler.tasks[0]
            try await scheduler.runNow(TaskRunPreview(task: original, argv: original.argv()))
            try await waitFor("the authorized run waits for preflight") { await network.count == 1 }
            _ = try store.modify(now: { clock.now }) { config in
                switch input {
                case "argv": config.tasks[0].arguments = ["different"]
                case "PATH": config.tasks[0].environment["PATH"] = "/bin"
                case "folder": config.tasks[0].workingDirectory = store.directory.path
                default: config.tasks[0].environment["FIXTURE_MODE"] = "changed"
                }
            }
            await network.allowFirst()
            await scheduler.waitUntilIdle()
            let result = history(scheduler, job.id).last
            expect(launcher.requests.isEmpty && result?.status == .launchFailed &&
                   result?.summary == TaskScheduler.EditError.runPreviewChanged.localizedDescription,
                   "changing \(input) while the clicked run waits requires a fresh click")
        }
        print("PASS: queued UI runs recheck argv, effective PATH, folder and environment before staging")

        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00")), network = HeldNetwork()
            let scheduler = TaskScheduler(store: store, launcher: launcher, network: network, now: { clock.now })
            let first = store.directory.appendingPathComponent("first")
            let second = store.directory.appendingPathComponent("second")
            for dir in [first, second] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
            let tool = "fixture-tool"
            let shown = second.appendingPathComponent(tool)
            let echo = URL(fileURLWithPath: "/bin/echo")
            try FileManager.default.createSymbolicLink(at: shown, withDestinationURL: echo)
            await scheduler.start()
            var job = task("Pinned preview argv", .interval(minutes: 60))
            job.executable = tool
            job.path = first.path + ":" + second.path
            job.needsNetwork = true
            try await scheduler.add(job)
            let original = scheduler.tasks[0]
            let preview = TaskRunPreview(task: original, argv: original.argv())
            expect(preview.argv.first == shown.path, "the preview shows the available candidate")
            try await scheduler.runNow(preview)
            try await waitFor("wait before launcher resolves argv") { await network.count == 1 }
            let newlyAvailable = first.appendingPathComponent(tool)
            try FileManager.default.createSymbolicLink(at: newlyAvailable, withDestinationURL: echo)
            expect(original.argv().first == newlyAvailable.path, "PATH would now pick the new earlier candidate")
            _ = try store.modify(now: { clock.now }) { $0.tasks[0].name = "Updated label only" }
            await network.allowFirst()
            await scheduler.waitUntilIdle()
            expect(launcher.requests.count == 1 && launcher.requests[0].argv == preview.argv &&
                   launcher.requests[0].name == "Updated label only" && launcher.runs[0].resumed,
                   "the displayed argv survives the wait and unrelated edits")
        }

        for manual in [false, true] {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00")), network = HeldNetwork()
            let scheduler = TaskScheduler(store: store, launcher: launcher, network: network, now: { clock.now })
            await scheduler.start()
            var job = task("Clear Needs network", .interval(minutes: 5))
            job.needsNetwork = true
            try await scheduler.add(job)
            if manual { try await scheduler.runNow(job.id) }
            else { clock.now += 300; await scheduler.evaluate() }
            try await waitFor("the original claim is waiting on the network") { await network.count == 1 }
            let runID = scheduler.runtime(job.id)?.current?.runID
            _ = try store.modify(now: { clock.now }) { $0.tasks[0].needsNetwork = false }
            await scheduler.reloadFromDisk()
            await scheduler.waitUntilIdle()
            expect(launcher.requests.count == 1 && launcher.requests[0].runID == runID && launcher.requests[0].notes.isEmpty,
                   "clearing Needs network resumes the existing claim without a path callback or timeout note")
            await network.allowFirst(online: false)
            await settle()
            expect(launcher.requests.count == 1 && history(scheduler, job.id).last?.status == .succeeded,
                   "the superseded network response cannot start a second run")
        }

        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00")), network = HeldNetwork()
            let scheduler = TaskScheduler(store: store, launcher: launcher, network: network, now: { clock.now })
            await scheduler.start()
            var job = task("Recheck Needs network", .interval(minutes: 5))
            job.needsNetwork = true
            try await scheduler.add(job)
            try await scheduler.runNow(job.id)
            try await waitFor("the first wait entered") { await network.count == 1 }
            let originalRunID = scheduler.runtime(job.id)?.current?.runID
            let gate = DispatchSemaphore(value: 0)
            let first = OnceFlag()
            launcher.afterSpawn = { _ in
                if first.take() {
                    expect(gate.wait(timeout: .now() + .seconds(10)) == .success, "the network-change fixture was released")
                }
            }
            _ = try store.modify(now: { clock.now }) { $0.tasks[0].needsNetwork = false }
            await scheduler.reloadFromDisk()
            try await waitFor("the same claim prepares without a network requirement") { launcher.requests.count == 1 }
            _ = try store.modify(now: { clock.now }) { $0.tasks[0].needsNetwork = true }
            await scheduler.reloadFromDisk()
            gate.signal()
            try await waitFor("the re-enabled requirement starts a distinct wait") { await network.count == 2 }
            await network.allowFirst(online: false)
            await settle()
            expect(launcher.requests.count == 1 && launcher.runs[0].aborted && !launcher.runs[0].resumed
                   && scheduler.status(job.id) == .waitingForNetwork,
                   "the old response cannot satisfy a new wait for the same claim")
            await network.allowFirst()
            await scheduler.waitUntilIdle()
            expect(launcher.requests.count == 2 && launcher.requests.allSatisfy { $0.runID == originalRunID }
                   && launcher.runs[1].resumed && launcher.requests[1].notes.isEmpty,
                   "only the new wait authorizes release of the original run ID")
            print("TASK-R4-6 network toggle: one claim survives, and an earlier response cannot satisfy a later wait")
        }

        for reload in [true, false] {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00")), network = HeldNetwork()
            let scheduler = TaskScheduler(store: store, launcher: launcher, network: network, now: { clock.now })
            await scheduler.start()
            var job = task("Pending", .interval(minutes: 30))
            job.needsNetwork = true
            try await scheduler.add(job)
            try await scheduler.runNow(job.id)
            try await waitFor("run is held before spawning") {
                let waiting = await network.count
                return waiting == 1 && scheduler.status(job.id) == .waitingForNetwork
            }
            try store.write(Data("{bad".utf8), to: store.configURL)
            if reload {
                await scheduler.reloadFromDisk()
                expect(!scheduler.isActive(job.id), "reload immediately cancels the pending start")
            }
            await network.allowFirst()
            await scheduler.waitUntilIdle()
            expect(launcher.requests.isEmpty && history(scheduler, job.id).last?.status == .stopped
                   && scheduler.configError != nil, "broken disk config prevents spawning with or without a reload")
        }

        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00")), network = HeldNetwork()
            let scheduler = TaskScheduler(store: store, launcher: launcher, network: network, now: { clock.now })
            await scheduler.start()
            var job = task("Reused ID", .interval(minutes: 30))
            job.needsNetwork = true
            try await scheduler.add(job)
            try await scheduler.runNow(job.id)
            try await waitFor("the removed task has a pending callback") { await network.count == 1 }
            try await scheduler.delete(scheduler.tasks.first { $0.id == job.id }!)
            try await scheduler.add(job)
            try await scheduler.runNow(job.id)
            try await waitFor("both network callbacks are pending") { await network.count == 2 }
            await network.allowFirst()
            await settle()
            expect(scheduler.status(job.id) == .waitingForNetwork && launcher.requests.isEmpty,
                   "the removed task's callback leaves the new task waiting")
            await network.allowFirst()
            await scheduler.waitUntilIdle()
            expect(launcher.requests.count == 1, "only the new task starts")
        }

        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            let job = task("Job", .interval(minutes: 5))
            try store.save(TaskConfig(tasks: [job]))
            let runtime = TaskStateFile(tasks: [job.id: TaskRuntimeState(anchor: clock.now)])
            try store.save(runtime)
            let original = try Data(contentsOf: store.stateURL)
            expect(chmod(store.stateURL.path, 0) == 0, "make state unreadable")
            let scheduler = await makeScheduler(store, launcher, clock)
            do {
                try await scheduler.runNow(job.id)
                fatalError("an unreadable state accepted a run")
            } catch TaskScheduler.EditError.unavailable {}
            await settle()
            expect(scheduler.warning?.contains("Could not read state.json") == true
                   && scheduler.nextWake == nil && launcher.requests.isEmpty, "unreadable state blocks runs and reports a read error")
            expect(chmod(store.stateURL.path, 0o600) == 0, "restore state readability")
            let preserved = try Data(contentsOf: store.stateURL)
            expect(preserved == original, "unreadable state was not replaced")
            clock.now = clock.now.addingTimeInterval(300)
            await scheduler.evaluate(retryState: true)
            await scheduler.waitUntilIdle()
            expect(scheduler.warning == nil && scheduler.nextWake != nil && launcher.requests.count == 1,
                   "waking after the state is readable again activates scheduling and catches up")
        }

        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            let scheduler = await makeScheduler(store, launcher, clock, online: false)
            var job = task("Net", .daily(hour: 12, minute: 0))
            job.needsNetwork = true
            try await scheduler.add(job)
            clock.now = at("2026-12-01 12:00:01")
            await scheduler.evaluate(); await scheduler.waitUntilIdle()
            expect(launcher.requests.count == 1 && launcher.requests[0].notes.first?.contains("no network") == true, "runs after the network wait")
        }

        // Atomic replacements work even when no distributed notification is delivered.
        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            let job = task("Watched task", .interval(minutes: 5))
            try store.save(TaskConfig(tasks: [job]))
            let scheduler = TaskScheduler(store: store, launcher: launcher, network: FakeNetwork(online: true), now: { clock.now })
            var changes = 0
            scheduler.onChange = { changes += 1 }
            await scheduler.start(watchingConfig: true)
            defer { scheduler.stopWatchingConfig() }
            for name in ["First replacement", "Second replacement"] {
                _ = try store.modify(now: { clock.now }) { $0.tasks[0].name = name }
                for _ in 0..<40 where scheduler.tasks.first?.name != name { await settle() }
                expect(scheduler.tasks.first?.name == name, "directory watch picks up each atomic replacement")
            }
            let previousChanges = changes
            try store.save(scheduler.config)
            try store.save(scheduler.state)
            for _ in 0..<4 { await settle() }
            expect(changes == previousChanges, "unchanged definition and runtime writes do not reload or re-arm")
            var edited = scheduler.tasks[0]
            let original = edited
            edited.name = "From the scheduler"
            try await scheduler.update(edited, original: original)
            for _ in 0..<4 { await settle() }
            expect(changes == previousChanges + 1, "a scheduler config write is applied once")
        }

        // 13. Launch failure shows in the indicator; environment and argv are passed as given.
        for failClaim in [true, false] {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            let scheduler = await makeScheduler(store, launcher, clock)
            let job = task("Write barrier", .interval(minutes: 30))
            try await scheduler.add(job)
            @Sendable func blockSave() throws {
                try FileManager.default.removeItem(at: store.stateURL)
                try FileManager.default.createDirectory(at: store.stateURL, withIntermediateDirectories: false)
            }
            if failClaim { try blockSave() } else { launcher.afterSpawn = { _ in try blockSave() } }
            try await scheduler.runNow(job.id)
            await scheduler.waitUntilIdle()
            expect(history(scheduler, job.id).last?.status == .launchFailed && scheduler.runtime(job.id)?.current == nil,
                   "failed write is reported as a launch failure")
            if failClaim {
                expect(launcher.runs.isEmpty, "a failed claim write prevents spawning")
            } else {
                expect(launcher.runs.count == 1 && launcher.runs[0].aborted && !launcher.runs[0].resumed,
                       "a failed PID write aborts the child before it resumes")
            }
        }

        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            launcher.failLaunch = true
            let scheduler = await makeScheduler(store, launcher, clock)
            let job = task("Broken tool", .daily(hour: 12, minute: 0))
            try await scheduler.add(job)
            clock.now = at("2026-12-01 12:00:01")
            await scheduler.evaluate(); await scheduler.waitUntilIdle()
            expect(history(scheduler, job.id).last?.status == .launchFailed && scheduler.failedTaskNames == ["Broken tool"], "launch failure recorded")
            launcher.failLaunch = false
            try await scheduler.runNow(job.id); await scheduler.waitUntilIdle()
            expect(scheduler.failedTaskNames.isEmpty, "a later success clears the indicator")
            expect(launcher.requests[0].argv == ["/bin/echo", "hi"], "argv passed without a shell")
            expect(launcher.requests[0].environment["PROCESSES_TASK_RUN"] == "\(job.id)/\(launcher.requests[0].runID)", "run marker set")
            // A clock moved far back does not silence the task for days.
            clock.now = at("2026-11-20 09:00")
            await scheduler.evaluate()
            expect(scheduler.nextWake == at("2026-11-20 12:00"), "clock moved back: next run is today, not after the old date")
        }
        // Recurring and interactive work can block the task queue without blocking AppKit.
        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            let scheduler = await makeScheduler(store, launcher, clock)
            let duplicate = TaskScheduler(store: store)
            let owner = try await scheduler.acquireOwnership()
            let other = try await duplicate.acquireOwnership()
            expect(owner == store.notificationScope && other == nil, "only one scheduler can own a support directory")
            let job = task("Contended edits", .interval(minutes: 30))
            try await scheduler.add(job)

            let edits: [(String, (TaskDefinition) async throws -> Void)] = [
                ("setEnabled", { try await scheduler.setEnabled($0, false) }),
                ("update", { original in
                    var edited = original
                    edited.name = "Committed edit"
                    try await scheduler.update(edited, original: original)
                }),
                ("delete", { try await scheduler.delete($0) }),
            ]
            for (name, edit) in edits {
                let original = scheduler.tasks[0]
                let fd = holdConfigLock(store)
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(450)) { close(fd) }
                let begin = ContinuousClock.now
                let action = Task { try await edit(original) }
                try await Task.sleep(for: .milliseconds(70))
                let wake = ContinuousClock.now - begin
                expect(wake < .milliseconds(300) && scheduler.tasks[0] == original,
                       "the main actor remains responsive while \(name) waits for the lock")
                do {
                    try await scheduler.setEnabled(original, true)
                    fatalError("a conflicting action queued behind \(name)")
                } catch TaskScheduler.EditError.actionInFlight {}
                try await action.value
                let elapsed = ContinuousClock.now - begin
                expect(elapsed >= .milliseconds(400), "the competing lock lasted at least 400 ms")
                print("TASK-RESPONSIVENESS \(name): main actor woke in \(wake), action completed in \(elapsed)")
            }
            expect(scheduler.tasks.isEmpty, "committed delete is visible after completion")

            try await scheduler.add(job)
            let original = scheduler.tasks[0]
            let locked = holdConfigLock(store)
            defer { close(locked) }
            let start = ContinuousClock.now
            do {
                try await scheduler.setEnabled(original, false)
                fatalError("a permanently held lock allowed an edit")
            } catch TaskStore.Failure.configLockTimedOut {}
            let elapsed = ContinuousClock.now - start
            expect(elapsed >= .milliseconds(1800) && elapsed < .seconds(3) && scheduler.tasks[0] == original,
                   "a contended edit reports timeout and leaves the committed state intact")
            print("TASK-RESPONSIVENESS lock timeout: \(elapsed)")
        }

        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            let scheduler = await makeScheduler(store, launcher, clock)
            let job = task("Stalled working folder", .interval(minutes: 5))
            try await scheduler.add(job)
            let probe = DispatchSemaphore(value: 0)
            launcher.afterSpawn = { _ in
                expect(!Thread.isMainThread, "working-folder probe must run off the main thread")
                _ = probe.wait(timeout: .now() + .seconds(2))
            }
            clock.now += 300
            await scheduler.evaluate()
            for _ in 0..<100 where launcher.requests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
            expect(launcher.requests.count == 1, "the scheduled launch entered the simulated folder probe")
            let start = ContinuousClock.now
            try await Task.sleep(for: .milliseconds(70))
            let elapsed = ContinuousClock.now - start
            let staged = try store.loadState().file.tasks[job.id]?.current
            expect(elapsed < .milliseconds(300) && staged != nil && staged?.pid == nil && !launcher.runs[0].resumed,
                   "the main actor stays responsive with a durable claim and no resumed child during the stalled probe")
            probe.signal()
            await scheduler.waitUntilIdle()
            expect(launcher.runs[0].resumed, "the child resumes after the probe and PID write")
            print("TASK-RESPONSIVENESS stalled probe: main actor woke in \(elapsed)")
        }

        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            let writes = StateWrites()
            launcher.auto = nil
            let jobs = (1...50).map { task("Due \($0)", .interval(minutes: 5)) }
            try store.save(TaskConfig(tasks: jobs))
            var state = TaskStateFile()
            for job in jobs {
                var runtime = TaskRuntimeState(anchor: clock.now)
                for number in 1...50 {
                    runtime.append(RunRecord(id: "old-\(number)", trigger: .manual, startedAt: clock.now,
                                             duration: 1, status: .succeeded, summary: String(repeating: "detail ", count: 45)))
                }
                state.tasks[job.id] = runtime
            }
            try store.save(state)
            let scheduler = TaskScheduler(store: store, launcher: launcher, network: FakeNetwork(online: true),
                                          now: { clock.now }, calendar: { clock.calendar },
                                          saveState: { try writes.save($0, $1) })
            await scheduler.start()
            writes.reset()
            launcher.afterSpawn = { _ in
                let claimWrite = writes.writes.first
                expect(claimWrite?.claims == 50 && claimWrite?.pids.isEmpty == true,
                       "all 50 claims are durable before any child is prepared")
            }
            launcher.onResume = { pid in
                let identityWrite = writes.writes.last
                expect(identityWrite?.claims == 50 && identityWrite?.pids.contains(pid) == true
                       && identityWrite?.startedPIDs.contains(pid) == false,
                       "each process identity is durable when its own ready batch resumes")
            }

            clock.now += 300
            let start = ContinuousClock.now
            let evaluate = Task { await scheduler.evaluate() }
            try await Task.sleep(for: .milliseconds(70))
            let wake = ContinuousClock.now - start
            expect(wake < .milliseconds(300), "50 due slots do not block a main-actor heartbeat")
            await evaluate.value
            try await waitFor("all release times reach the committed snapshot", timeout: .seconds(15)) {
                launcher.runs.count == 50 && jobs.allSatisfy { scheduler.runtime($0.id)?.current?.startedAt != nil }
            }
            let disk = try store.loadState().file
            let active = disk.tasks.values.compactMap(\.current)
            expect(launcher.runs.count == 50 && launcher.runs.allSatisfy(\.resumed) && active.count == 50
                   && active.allSatisfy { $0.pid != nil && $0.pidStartSeconds == 1_000 && $0.pidStartMicroseconds == 7 },
                   "all 50 children resume with their exact process identity persisted")
            let transitions = zip(writes.writes, writes.writes.dropFirst())
            let pidWrites = transitions.filter { before, after in before.pids != after.pids }.count
            let startWrites = transitions.filter { before, after in before.startedPIDs != after.startedPIDs }.count
            let launchWrites = writes.writes.count
            expect(pidWrites > 0 && pidWrites < 50 && startWrites == pidWrites && launchWrites == 1 + pidWrites + startWrites,
                   "claims, PID barriers and observed start times are coalesced")
            for run in launcher.runs { run.finish(RunOutcome(status: .succeeded, endedAt: clock.now)) }
            await scheduler.waitUntilIdle()
            let final = try store.loadState().file
            let resultWrites = writes.writes.count - launchWrites
            expect(resultWrites >= 1 && resultWrites < 50 && final.tasks.values.allSatisfy { $0.current == nil },
                   "all completions are persisted with fewer than one write per result")
            print("TASK-BATCH 50 runs: main actor woke in \(wake); 1 claim, \(pidWrites) PID, \(startWrites) start, \(resultWrites) result writes")
        }

        enum LateEdit: CaseIterable {
            case disable, replace, command
        }
        for edit in LateEdit.allCases {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            let job = task("Changed during PID write", .interval(minutes: 5))
            let edited = OnceFlag()
            let scheduler = TaskScheduler(store: store, launcher: launcher, now: { clock.now }, calendar: { clock.calendar },
                                          saveState: { store, state in
                try store.save(state)
                guard let current = state.tasks[job.id]?.current, current.pid != nil, current.startedAt == nil,
                      edited.take() else { return }
                // Independent config edits use the normal file lock. Inject after the PID has reached disk.
                switch edit {
                case .disable:
                    _ = try store.modify(now: { clock.now }) { $0.tasks[0].enabled = false }
                case .replace:
                    _ = try store.modify(now: { clock.now }) { $0.tasks.removeAll() }
                    var replacement = job
                    replacement.arguments = ["replacement"]
                    _ = try store.modify(now: { clock.now }) { $0.tasks.append(replacement) }
                case .command:
                    _ = try store.modify(now: { clock.now }) { $0.tasks[0].arguments = ["updated"] }
                }
            })
            await scheduler.start()
            try await scheduler.add(job)
            let originalGeneration = scheduler.tasks[0].creationID
            clock.now += 300
            await scheduler.evaluate()
            await scheduler.waitUntilIdle()
            expect(launcher.runs.count == (edit == .command ? 2 : 1)
                   && launcher.runs[0].aborted && !launcher.runs[0].resumed, "a stale suspended handle cannot run after a config edit")
            switch edit {
            case .disable:
                expect(!scheduler.tasks[0].enabled && history(scheduler, job.id).last?.status == .stopped,
                       "a scheduled disable cancels the same-generation claim")
            case .replace:
                expect(scheduler.tasks[0].creationID != originalGeneration && history(scheduler, job.id).isEmpty,
                       "a replacement receives neither the old command nor the old run record")
            case .command:
                expect(launcher.requests.map(\.runID).first == launcher.requests.map(\.runID).last
                       && launcher.requests.last?.argv == ["/bin/echo", "updated"]
                       && launcher.runs[1].resumed && history(scheduler, job.id).last?.status == .succeeded,
                       "a same-generation command edit reprobes and resumes the latest command for the existing claim")
            }
        }
        print("TASK-R4-2 config gate: disable, replacement and command edit committed after the PID write")


        for byteOnlyEdit in [false, true] {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            var definition = task("Clicked run changed before release", .interval(minutes: 60))
            definition.environment["FIXTURE_MODE"] = "\u{00E9}"
            let job = definition
            let edited = OnceFlag()
            let scheduler = TaskScheduler(store: store, launcher: launcher, now: { clock.now }, saveState: { store, state in
                try store.save(state)
                guard let current = state.tasks[job.id]?.current, current.pid != nil, current.startedAt == nil,
                      edited.take() else { return }
                _ = try store.modify(now: { clock.now }) {
                    if byteOnlyEdit { $0.tasks[0].environment["FIXTURE_MODE"] = "e\u{0301}" }
                    else { $0.tasks[0].arguments = ["after PID"] }
                }
            })
            await scheduler.start()
            try await scheduler.add(job)
            let original = scheduler.tasks[0]
            try await scheduler.runNow(TaskRunPreview(task: original, argv: original.argv()))
            await scheduler.waitUntilIdle()
            let result = history(scheduler, job.id).last
            expect(launcher.runs.count == 1 && launcher.runs[0].aborted && !launcher.runs[0].resumed &&
                   result?.status == .launchFailed && result?.summary == TaskScheduler.EditError.runPreviewChanged.localizedDescription,
                   "the locked release gate aborts the approved child and never retries the edited command")
        }
        print("PASS: a CLI edit after the PID write, including a byte-only environment edit, aborts a clicked run")

        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            let scheduler = await makeScheduler(store, launcher, clock)
            let stopJob = task("Cancel at release lock", .interval(minutes: 5))
            let peer = task("Peer at release lock", .interval(minutes: 5))
            try await scheduler.add(stopJob)
            try await scheduler.add(peer)
            var lock = holdConfigLock(store)
            defer { if lock >= 0 { close(lock) } }
            clock.now += 300
            await scheduler.evaluate()
            try await waitFor("both suspended process identities are durable while the lock is held", timeout: .seconds(1)) {
                guard let state = try? store.loadState().file else { return false }
                return state.tasks[stopJob.id]?.current?.pid != nil && state.tasks[peer.id]?.current?.pid != nil
            }
            let original = scheduler.runtime(stopJob.id)!.current!.runID
            let stop = Task { try await scheduler.stop(stopJob.id) }
            try await waitFor("Stop records cancellation before the writer releases the lock", timeout: .seconds(1)) {
                history(scheduler, stopJob.id).last?.status == .stopped
            }
            try await stop.value
            let oldIndex = launcher.requests.firstIndex { $0.runID == original }!
            let old = launcher.runs[oldIndex]
            try await waitFor("the cancelled handle is reaped while the writer still holds the lock", timeout: .seconds(1)) {
                old.aborted
            }
            let cancelled = try store.loadState().file.tasks[stopJob.id]
            expect(!old.resumed && cancelled?.current == nil && cancelled?.lastAttempt?.id == original,
                   "the suspended handle never ran and cancellation is durable")
            try await scheduler.runNow(stopJob.id)
            let newID = scheduler.runtime(stopJob.id)!.current!.runID
            expect(newID != original && launcher.runs.allSatisfy { !$0.resumed },
                   "a new claim can queue during contention without releasing the old handle or its peer")
            close(lock)
            lock = -1
            await scheduler.waitUntilIdle()
            expect(launcher.runs.count == 3 && launcher.runs.filter(\.resumed).count == 2 &&
                   history(scheduler, stopJob.id).map(\.id) == [original, newID] &&
                   history(scheduler, peer.id).last?.status == .succeeded,
                   "release after contention preserves the cancelled record and runs only the live claims")
            print("TASK-R5-1 contended gate: Stop and a new request committed while two durable PIDs awaited release")
        }

        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            let scheduler = await makeScheduler(store, launcher, clock)
            let job = task("Reconcile staged task", .interval(minutes: 5))
            try await scheduler.add(job)
            var lock = holdConfigLock(store)
            defer { if lock >= 0 { close(lock) } }
            clock.now += 300
            await scheduler.evaluate()
            try await waitFor("a PID is staged while the writer holds the lock", timeout: .seconds(1)) {
                (try? store.loadState().file.tasks[job.id]?.current?.pid) != nil
            }
            let original = scheduler.runtime(job.id)!.current!.runID
            clock.now += 300
            await scheduler.evaluate()
            let latestDue = clock.now
            expect(history(scheduler, job.id).last?.status == .skipped,
                   "the transaction queue accounts for an overlapping slot during release contention")

            // This fixture is the writer and still holds the config lock.
            var edited = scheduler.config
            edited.tasks[0].arguments = ["updated after stage"]
            try store.save(edited)
            close(lock)
            lock = -1
            await scheduler.waitUntilIdle()
            let runtime = try store.loadState().file.tasks[job.id]
            expect(runtime?.lastDueAt == latestDue && runtime?.history.map(\.status) == [.skipped, .succeeded] &&
                   runtime?.lastAttempt?.id == original, "restaging a stale definition keeps newer runtime changes")
            expect(launcher.runs.count == 2 && launcher.runs[0].aborted && !launcher.runs[0].resumed &&
                   launcher.runs[1].resumed && launcher.requests[1].argv == ["/bin/echo", "updated after stage"],
                   "only the newest definition can resume")
            print("TASK-R5-1 stale batch: restaging preserves the overlap committed while the lock was held")
        }

        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            var definition = task("Started at release", .interval(minutes: 60))
            definition.timeoutMinutes = 1
            let job = definition
            let delayed = OnceFlag()
            launcher.auto = nil
            let scheduler = TaskScheduler(store: store, launcher: launcher, now: { clock.now }, calendar: { clock.calendar },
                                          saveState: { store, state in
                if let current = state.tasks[job.id]?.current, current.pid != nil, current.startedAt == nil, delayed.take() {
                    clock.now += 600
                }
                try store.save(state)
            })
            await scheduler.start()
            try await scheduler.add(job)
            let claimedAt = clock.now
            let releasedAt = claimedAt.addingTimeInterval(600)
            launcher.onResume = { pid in
                let state = try! store.loadState().file.tasks[job.id]!
                expect(clock.now == releasedAt && state.current?.pid == pid && state.current?.startedAt == nil
                       && state.current?.launchTimeoutMinutes == 1 && launcher.requests.first?.timeout == 60,
                       "the PID and launcher timeout are durable before the release timestamp can be sampled")
                let lockURL = store.directory.appendingPathComponent(".tasks.lock")
                let fd = open(lockURL.path, O_RDWR | O_CLOEXEC)
                expect(fd >= 0, "the config lock exists")
                defer { close(fd) }
                expect(flock(fd, LOCK_EX | LOCK_NB) != 0 && errno == EWOULDBLOCK,
                       "a different config writer cannot acquire the lock during resume")
            }
            try await scheduler.runNow(job.id)
            try await waitFor("the release timestamp is published") {
                scheduler.runtime(job.id)?.current?.startedAt == releasedAt
            }
            let disk = try store.loadState().file
            expect(disk.tasks[job.id]?.lastStartedAt == releasedAt, "the actual release time is persisted")
            clock.now += 10
            for (missingStart, legacyTimeout) in [(false, false), (true, false), (false, true), (true, true)] {
                let restartStore = freshStore(), adopter = FakeLauncher()
                var editedConfig = scheduler.config
                editedConfig.tasks[0].timeoutMinutes = 15
                try restartStore.save(editedConfig)
                var saved = disk
                if missingStart {
                    saved.tasks[job.id]?.lastStartedAt = nil
                    saved.tasks[job.id]?.current?.startedAt = nil
                }
                if legacyTimeout { saved.tasks[job.id]?.current?.launchTimeoutMinutes = nil }
                try restartStore.save(saved)
                let survivor = FakeRun(pid: launcher.runs[0].pid, auto: nil)
                adopter.adoptable = survivor
                let restarted = await makeScheduler(restartStore, adopter, clock)
                let limit: TimeInterval = legacyTimeout ? 900 : 60
                expect(adopter.remainingTimeouts == [limit - (missingStart ? 0 : 10)],
                       "adoption uses the durable launch timeout even after a definition edit and falls back for legacy state")
                let recovered = try restartStore.loadState().file.tasks[job.id]?.current
                expect(recovered?.startedAt == (missingStart ? clock.now : releasedAt) &&
                       recovered?.launchTimeoutMinutes == (legacyTimeout ? 15 : 1),
                       "adoption durably records its start and timeout, including a legacy fallback")
                survivor.finish(RunOutcome(status: .succeeded, endedAt: clock.now))
                await restarted.waitUntilIdle()
            }
            launcher.runs[0].finish(RunOutcome(status: .succeeded, endedAt: clock.now))
            await scheduler.waitUntilIdle()
            expect(history(scheduler, job.id).last?.duration == 10, "elapsed result time excludes suspended preflight and PID write")
            print("PASS: timeout is durable before resume, survives definition edits, and falls back for legacy PID records")
        }

        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            let scheduler = await makeScheduler(store, launcher, clock)
            launcher.auto = nil
            let job = task("Stop during preparation", .interval(minutes: 5))
            let independent = task("Ready during blocked preparation", .interval(minutes: 5))
            try await scheduler.add(job)
            try await scheduler.add(independent)
            let gate = DispatchSemaphore(value: 0)
            let blockedID = job.id
            launcher.afterSpawn = { request in
                if request.taskID == blockedID {
                    expect(gate.wait(timeout: .now() + .seconds(10)) == .success, "the launch fixture was released")
                }
            }
            clock.now += 300
            await scheduler.evaluate()
            try await waitFor("the ready child can resume while the other probe is still blocked") {
                launcher.requests.count == 2 && scheduler.runtime(independent.id)?.current?.startedAt != nil
            }
            let blockedIndex = launcher.requests.firstIndex { $0.taskID == blockedID }!
            let readyIndex = launcher.requests.firstIndex { $0.taskID == independent.id }!
            let blocked = launcher.runs[blockedIndex]
            expect(!blocked.resumed && !blocked.aborted, "the blocked child is still suspended")
            try await scheduler.stop(job.id)
            let disk = try store.loadState().file
            expect(disk.tasks[job.id]?.current == nil && disk.tasks[job.id]?.lastAttempt?.status == .stopped,
                   "Stop commits cancellation while launch preparation is blocked")
            launcher.runs[readyIndex].finish(RunOutcome(status: .succeeded, endedAt: clock.now))
            try await waitFor("the unrelated completion commits while the probe remains blocked") {
                history(scheduler, independent.id).last?.status == .succeeded
            }
            gate.signal()
            await scheduler.waitUntilIdle()
            expect(blocked.aborted && !blocked.resumed && history(scheduler, job.id).last?.status == .stopped,
                   "a cancelled suspended child is reaped without resuming")
            print("TASK-R4-1 blocked launch: independent resume, completion and Stop committed before the probe returned")
        }

        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            let jobs = (1...6).map { task("Bounded launch \($0)", .interval(minutes: 5)) }
            try store.save(TaskConfig(tasks: jobs))
            let scheduler = await makeScheduler(store, launcher, clock)
            let gate = DispatchSemaphore(value: 0)
            launcher.afterSpawn = { _ in
                expect(gate.wait(timeout: .now() + .seconds(10)) == .success, "the bounded launch fixture was released")
            }
            clock.now += 300
            await scheduler.evaluate()
            try await waitFor("four launch workers reach the fixture") { launcher.requests.count >= 4 }
            await settle()
            expect(launcher.requests.count == 4, "blocked preparations consume at most four worker slots")
            for _ in jobs { gate.signal() }
            await scheduler.waitUntilIdle()
            expect(launcher.runs.count == jobs.count && launcher.runs.allSatisfy(\.resumed), "all queued tasks proceed after capacity opens")
        }

        for requiresAtClaim in [true, false] {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            let network = HeldNetwork()
            let scheduler = TaskScheduler(store: store, launcher: launcher, network: network,
                                          now: { clock.now }, calendar: { clock.calendar })
            await scheduler.start()
            let blockers = (1...4).map { task("Blocked launch \($0)", .interval(minutes: 5)) }
            let blockerIDs = Set(blockers.map(\.id))
            for job in blockers { try await scheduler.add(job) }
            var job = task("Wait while workers are busy", .interval(minutes: 60))
            job.needsNetwork = requiresAtClaim
            try await scheduler.add(job)
            let gate = DispatchSemaphore(value: 0)
            launcher.afterSpawn = { request in
                if blockerIDs.contains(request.taskID) {
                    expect(gate.wait(timeout: .now() + .seconds(10)) == .success, "the saturated launches were released")
                }
            }
            clock.now += 300
            await scheduler.evaluate()
            try await waitFor("all four launch slots are occupied") { launcher.requests.count == 4 }
            try await scheduler.runNow(job.id)
            let current = try store.loadState().file.tasks[job.id]?.current
            expect(current?.pid == nil && current != nil, "the later claim is durable before waiting")
            if !requiresAtClaim {
                _ = try store.modify(now: { clock.now }) { $0.tasks[$0.tasks.count - 1].needsNetwork = true }
                await scheduler.reloadFromDisk()
            }
            try await waitFor("the later network wait begins with all slots still occupied") {
                let waiting = await network.count
                return waiting == 1 && scheduler.status(job.id) == .waitingForNetwork
            }
            await network.allowFirst(online: false)
            try await waitFor("the network timeout is consumed before any slot frees") {
                scheduler.status(job.id) != .waitingForNetwork
            }
            expect(launcher.requests.count == 4 && launcher.runs.allSatisfy { !$0.resumed },
                   "the network wait did not consume another preparation slot")
            for _ in blockers { gate.signal() }
            await scheduler.waitUntilIdle()
            let launched = launcher.requests.filter { $0.taskID == job.id }
            let remainingWaits = await network.count
            expect(launched.count == 1 && launched[0].runID == current?.runID &&
                   launched[0].notes.first?.contains("no network") == true && remainingWaits == 0,
                   "the same claim prepares once capacity opens without starting a second network wait")
        }
        print("TASK-R5-3 saturated pool: a later claim and a new network requirement both wait before any worker frees")

        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            let reads = PreviewReads()
            let scheduler = TaskScheduler(store: store, launcher: launcher, now: { clock.now },
                                          readLogPreview: { reads.read($0, path: $1, lines: $2) })
            await scheduler.start()
            let job = task("Due during a blocked preview", .interval(minutes: 5))
            try await scheduler.add(job)
            let old = store.directory.appendingPathComponent("old.log").path
            let skipped = store.directory.appendingPathComponent("superseded.log").path
            let latest = store.directory.appendingPathComponent("latest.log")
            try store.write(Data("# header\n2026-12-01 11:00:00.000 out fixture line\n".utf8), to: latest)
            let opened = Task { await scheduler.previewLog(at: old, lines: 8) }
            try await waitFor("the first preview entered blocking I/O") { reads.paths == [old] }
            opened.cancel()
            let cancelled = await opened.value
            expect(cancelled == nil, "cancelling an active invocation drops its result before I/O returns")

            let intermediate = Task { await scheduler.previewLog(at: skipped, lines: 8) }
            await settle()
            let newest = Task { await scheduler.previewLog(at: latest.path, lines: 8) }
            let superseded = await intermediate.value
            expect(superseded == nil, "only the latest request waits for the preview worker")
            clock.now += 300
            await scheduler.evaluate()
            try await waitFor("a due launch and completion proceed while the preview is blocked") {
                history(scheduler, job.id).last?.status == .succeeded
            }
            expect(reads.paths == [old], "a stalled preview uses only one reader")
            reads.release.signal()
            let preview = await newest.value
            expect(reads.paths == [old, latest.path] && preview?.available == true && preview?.lines == ["11:00:00   fixture line"],
                   "only the latest waiting preview reads its bounded output")
            print("TASK-R4-3 blocked preview: due launch completed and only the latest request read")
        }

        // 14. Task processes never count as left behind by agents, even if they carried an agent marker.
        do {
            let marker = AgentMarker(kind: .claude, sessionID: "gone-session")
            var leftover = ProcessEntry(pid: 50_001, name: "node", owner: "me", uid: getuid(), startedSeconds: 1, startedMicroseconds: 0,
                                        parentPID: 1, command: "node server.js", agentMarker: marker)
            let plain = Attribution.build(from: [leftover], now: Date())
            expect(plain.leftoverCount == 1, "control: an orphan with an ended agent marker is a leftover")
            leftover.backgroundTaskRun = "task/run"
            let tasked = Attribution.build(from: [leftover], now: Date())
            expect(tasked.leftoverCount == 0 && tasked.liveSessions.isEmpty, "a background task process is not attributed to agents")
        }
        print("PASS: task scheduler (sleep catch-up once, app restart catch-up, catch-up limit, DST both ways, time zone changes, overlap skip, crash mid-run, crash before PID/resume, disable during run, damaged config/state, network wait, launch failure, clock moved back, task processes excluded from agent leftovers)")
    }
}

extension JSONDecoder {
    static var processes: JSONDecoder { TaskStore.decoder }
}

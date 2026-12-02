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
    let auto: RunOutcome?
    private(set) var resumed = false
    private(set) var aborted = false
    var deferStop = false
    private var outcome: RunOutcome?
    var endedAt: Date? { outcome?.endedAt }
    private var waiters: [CheckedContinuation<RunOutcome, Never>] = []
    init(pid: pid_t, auto: RunOutcome?) { self.pid = pid; self.auto = auto }
    func tail(_ count: Int) -> [String] { ["fake output"] }
    func resume() { resumed = true; if let auto { finish(auto) } }
    func abortBeforeResume() { aborted = true; finish(RunOutcome(status: .launchFailed)) }
    func stop() { if !deferStop { finish(RunOutcome(status: .stopped, signal: SIGTERM)) } }
    func finish(_ value: RunOutcome) {
        guard outcome == nil else { return }
        outcome = value
        waiters.forEach { $0.resume(returning: value) }
        waiters = []
    }
    func waitForExit() async -> RunOutcome {
        if let outcome { return outcome }
        return await withCheckedContinuation { waiters.append($0) }
    }
}

final class FakeLauncher: TaskLauncher, @unchecked Sendable {
    var requests: [LaunchRequest] = []
    var runs: [FakeRun] = []
    var auto: RunOutcome? = RunOutcome(status: .succeeded, exitCode: 0)
    var failLaunch = false
    var suspendedPIDs: Set<pid_t> = []
    var adoptable: FakeRun?
    var adopted: [pid_t] = []
    var resumedBeforeLaunchSaved = false
    var store: TaskStore?
    var afterSpawn: (() throws -> Void)?

    func launch(_ request: LaunchRequest) throws -> any RunningTask {
        if failLaunch { throw LaunchFailure(message: "“tool” was not found in PATH.") }
        requests.append(request)
        let run = FakeRun(pid: pid_t(40_000 + requests.count), auto: auto)
        runs.append(run)
        try afterSpawn?()
        return run
    }
    func adopt(pid: pid_t, seconds: UInt64, microseconds: UInt64, timeout: TimeInterval, logURL: URL?, marker: String?) -> (any RunningTask)? {
        adopted.append(pid)
        return suspendedPIDs.contains(pid) ? nil : adoptable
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

    func allowFirst() { waits.removeFirst().resume(returning: true) }
}

final class Clock: @unchecked Sendable {
    var now: Date
    var calendar = zoned("Europe/Berlin")
    init(_ now: Date) { self.now = now }
}

@MainActor
func settle() async {
    for _ in 0..<5 {
        for _ in 0..<50 { await Task.yield() }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
}

@MainActor
func makeScheduler(_ store: TaskStore, _ launcher: FakeLauncher, _ clock: Clock, online: Bool = true) -> TaskScheduler {
    let scheduler = TaskScheduler(store: store, launcher: launcher, network: FakeNetwork(online: online),
                                  now: { clock.now }, calendar: { clock.calendar })
    scheduler.start()
    return scheduler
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

        // 1. Sleep through several slots: one catch-up on wake, then the normal schedule.
        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-03-01 09:00"))
            let scheduler = makeScheduler(store, launcher, clock)
            let daily = task("Daily", .daily(hour: 12, minute: 0))
            try scheduler.add(daily)
            expect(scheduler.nextWake == at("2026-03-01 12:00"), "timer armed for the first slot")
            clock.now = at("2026-03-01 12:00:01")
            scheduler.evaluate(); await settle()
            expect(launcher.requests.count == 1 && history(scheduler, daily.id).last?.trigger == .scheduled, "on-time run")
            clock.now = at("2026-03-04 08:00") // slept through 2nd and 3rd
            scheduler.evaluate(); await settle()
            scheduler.evaluate(); await settle()
            expect(launcher.requests.count == 2, "several missed slots run exactly once after wake (got \(launcher.requests.count))")
            expect(history(scheduler, daily.id).last?.trigger == .catchUp, "marked as catch-up")
            expect(scheduler.runtime(daily.id)?.lastDueAt == at("2026-03-03 12:00"), "records when it should have fired")
            expect(scheduler.nextWake == at("2026-03-04 12:00"), "then the normal schedule")
            expect(launcher.runs.allSatisfy(\.resumed), "every run is resumed after its PID is saved")

            // 2. Shutdown / app not running: a new instance reading the same files catches up once.
            clock.now = at("2026-03-07 10:00")
            let restarted = makeScheduler(store, launcher, clock)
            await settle()
            expect(launcher.requests.count == 3, "catch-up after the app was not running")
            let again = makeScheduler(store, launcher, clock)
            await settle()
            expect(launcher.requests.count == 3, "a further restart does not repeat the run")
            _ = restarted; _ = again
        }

        // 3. Catch-up limit.
        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-03-01 09:00"))
            let scheduler = makeScheduler(store, launcher, clock)
            var limited = task("Limited", .daily(hour: 12, minute: 0))
            limited.catchUpLimitHours = 2
            try scheduler.add(limited)
            clock.now = at("2026-03-01 18:00")
            scheduler.evaluate(); await settle()
            expect(launcher.requests.isEmpty && history(scheduler, limited.id).last?.status == .skipped, "too late: skipped, not run")
            expect(scheduler.status(limited.id) == .finished(history(scheduler, limited.id).last!), "skipped is shown")
        }

        // 4. DST in Berlin: exactly one run per day across spring forward and fall back.
        for (start, days, expectedFirst) in [("2026-03-28 00:00", 3, "2026-03-29 03:00"), ("2026-10-24 00:00", 3, "2026-10-25 02:30 CEST")] {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at(start))
            let scheduler = makeScheduler(store, launcher, clock)
            let night = task("Night", .daily(hour: 2, minute: 30))
            try scheduler.add(night)
            let end = clock.now.addingTimeInterval(Double(days) * 86_400)
            while clock.now < end {
                clock.now = clock.now.addingTimeInterval(10 * 60)
                scheduler.evaluate()
                for _ in 0..<40 { await Task.yield() }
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
            let scheduler = makeScheduler(store, launcher, clock)
            let noon = task("Noon", .daily(hour: 12, minute: 0))
            try scheduler.add(noon)
            clock.now = at("2026-12-01 12:00:30")
            scheduler.evaluate(); await settle()
            clock.calendar = zoned("Asia/Tokyo")
            clock.now = at("2026-12-01 13:00") // 21:00 in Tokyo
            scheduler.evaluate(); await settle()
            expect(launcher.requests.count == 1, "moving east does not repeat today's run")
            expect(scheduler.nextWake == at("2026-12-02 12:00", "Asia/Tokyo"), "next run at 12:00 Tokyo time")
            clock.calendar = zoned("America/New_York")
            clock.now = at("2026-12-02 08:00", "America/New_York") // missed Tokyo noon while flying west
            scheduler.evaluate(); await settle()
            expect(launcher.requests.count == 2, "a slot missed during the zone change runs once")
            expect(scheduler.nextWake == at("2026-12-02 12:00", "America/New_York"), "then local noon in the new zone")
        }

        // 6. Run longer than its interval: no overlap, passed slots are recorded as skipped.
        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 10:00"))
            launcher.auto = nil
            let scheduler = makeScheduler(store, launcher, clock)
            let every10 = task("Every 10", .interval(minutes: 10))
            try scheduler.add(every10)
            clock.now = clock.now.addingTimeInterval(10 * 60 + 1)
            scheduler.evaluate(); await settle()
            expect(launcher.requests.count == 1, "first interval run")
            scheduler.runNow(every10.id); await settle()
            expect(launcher.requests.count == 1, "run now while running is ignored")
            for minutes in [20, 30] {
                clock.now = at("2026-12-01 10:00").addingTimeInterval(Double(minutes) * 60 + 1)
                scheduler.evaluate(); await settle()
            }
            expect(launcher.requests.count == 1, "no concurrent second run")
            expect(history(scheduler, every10.id).filter { $0.status == .skipped }.count == 2, "two slots skipped while running")
            if case .running = scheduler.status(every10.id) {} else { expect(false, "shown as running") }
            clock.now = at("2026-12-01 10:35")
            launcher.runs[0].finish(RunOutcome(status: .succeeded, exitCode: 0)); await settle()
            expect(launcher.requests.count == 1, "finishing does not trigger an immediate extra run")
            clock.now = at("2026-12-01 10:40:01")
            scheduler.evaluate(); await settle()
            expect(launcher.requests.count == 2, "schedule resumes at the next slot")
        }

        // 7. Crash during a run (process gone): recorded as interrupted, never repeated.
        for overlap in [true, false] {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            launcher.auto = nil
            let scheduler = makeScheduler(store, launcher, clock)
            let job = task("Slot boundary", .interval(minutes: 5))
            try scheduler.add(job)
            scheduler.runNow(job.id); await settle()
            let slot = at("2026-12-01 11:05")
            clock.now = slot.addingTimeInterval(0.5)
            let exit = slot.addingTimeInterval(overlap ? 0.25 : -0.25)
            launcher.runs[0].finish(RunOutcome(status: .succeeded, endedAt: exit))
            if !overlap { scheduler.evaluate() } // timer arrives before the completion callback
            await settle()
            let skipped = history(scheduler, job.id).contains { $0.slot == slot && $0.status == .skipped }
            expect(skipped == overlap && launcher.requests.count == (overlap ? 1 : 2),
                   "the slot is only skipped when it precedes the leader's exit")
            if !overlap { launcher.runs[1].finish(RunOutcome(status: .succeeded)); await settle() }
        }

        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            launcher.auto = nil
            let scheduler = makeScheduler(store, launcher, clock)
            let job = task("Recreated task", .interval(minutes: 10))
            try scheduler.add(job)
            scheduler.runNow(job.id); await settle()
            let oldRun = launcher.runs[0]
            oldRun.deferStop = true
            try scheduler.delete(scheduler.tasks.first { $0.id == job.id }!)
            try scheduler.add(job)
            scheduler.runNow(job.id); await settle()
            let newRunID = scheduler.runtime(job.id)?.current?.runID
            oldRun.finish(RunOutcome(status: .stopped)); await settle()
            expect(scheduler.isActive(job.id) && newRunID != nil && scheduler.runtime(job.id)?.current?.runID == newRunID
                   && history(scheduler, job.id).isEmpty, "completion of the removed run leaves the replacement run alone")
            launcher.runs[1].finish(RunOutcome(status: .succeeded)); await settle()
            expect(history(scheduler, job.id).last?.id == newRunID, "only the replacement run is recorded")
        }

        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            launcher.auto = nil
            let crashed = makeScheduler(store, launcher, clock)
            let job = task("Job", .daily(hour: 12, minute: 0))
            try crashed.add(job)
            clock.now = at("2026-12-01 12:00:01")
            crashed.evaluate(); await settle()
            let saved = try JSONDecoder.processes.decode(TaskStateFile.self, from: Data(contentsOf: store.stateURL))
            expect(saved.tasks[job.id]?.current?.pid == launcher.runs[0].pid, "PID is on disk while the run is going")
            clock.now = at("2026-12-01 12:05")
            let recovered = makeScheduler(store, launcher, clock)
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
            let crashed = makeScheduler(store, launcher, clock)
            let job = task("Job", .daily(hour: 12, minute: 0))
            try crashed.add(job)
            clock.now = at("2026-12-01 12:00:01")
            crashed.evaluate(); await settle()
            let survivor = FakeRun(pid: launcher.runs[0].pid, auto: nil)
            launcher.adoptable = survivor
            let recovered = makeScheduler(store, launcher, clock)
            await settle()
            if case .running = recovered.status(job.id) {} else { expect(false, "adopted run shown as running") }
            recovered.runNow(job.id); await settle()
            expect(launcher.requests.count == 1, "no second run beside an adopted one")
            survivor.finish(RunOutcome(status: .interrupted, summary: "exit code unknown")); await settle()
            expect(history(recovered, job.id).last?.status == .interrupted && launcher.requests.count == 1, "adopted run completes once")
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
            let scheduler = makeScheduler(store, launcher, clock)
            await settle()
            expect(launcher.requests.isEmpty, "the ambiguous slot is not replayed")
            expect(launcher.adopted == (savedPID ? [31_338] : []), "recovery only checks a saved process identity")
            expect(history(scheduler, job.id).last?.slot == at("2026-12-01 12:00")
                   && history(scheduler, job.id).last?.status == .interrupted, "the original slot is recorded as interrupted")
            let again = makeScheduler(store, launcher, clock)
            await settle()
            expect(launcher.requests.isEmpty, "the interrupted slot is not repeated after another restart")
            _ = again
        }

        // 10. Disabling during a run lets it finish; nothing runs afterwards.
        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            launcher.auto = nil
            let scheduler = makeScheduler(store, launcher, clock)
            let job = task("Job", .interval(minutes: 30))
            try scheduler.add(job)
            clock.now = at("2026-12-01 11:30:01")
            scheduler.evaluate(); await settle()
            try scheduler.setEnabled(scheduler.tasks.first { $0.id == job.id }!, false)
            if case .running = scheduler.status(job.id) {} else { expect(false, "still running after disable") }
            launcher.runs[0].finish(RunOutcome(status: .succeeded, exitCode: 0)); await settle()
            expect(scheduler.status(job.id) == .disabled && history(scheduler, job.id).last?.status == .succeeded, "finished, now disabled")
            clock.now = at("2026-12-01 14:00")
            scheduler.evaluate(); await settle()
            expect(launcher.requests.count == 1 && scheduler.nextRun(job.id) == nil, "disabled task does not run")
            // Re-enabling does not catch up the disabled period.
            try scheduler.setEnabled(scheduler.tasks.first { $0.id == job.id }!, true); await settle()
            expect(launcher.requests.count == 1, "enabling starts counting from now")
            scheduler.runNow(job.id); await settle()
            expect(launcher.requests.count == 2 && scheduler.runtime(job.id)?.current?.trigger == .manual, "run now works")
            scheduler.stop(job.id); await settle()
            expect(history(scheduler, job.id).last?.status == .stopped && history(scheduler, job.id).last?.trigger == .manual && scheduler.failedTaskNames.isEmpty, "stopped by user is not a failure")
        }

        // 11. Broken config: nothing runs, a copy is kept, editing is blocked until reset.
        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            let scheduler = makeScheduler(store, launcher, clock)
            let job = task("Offline enable", .interval(minutes: 30))
            try scheduler.add(job)
            func edit(_ command: String, at date: Date) {
                let environment = TaskCLI.Environment(store: store, now: { date })
                let result = TaskCLI.run(["ProcessesMenu", command, job.id], environment: environment)
                expect(result.code == 0, "offline edit succeeded: \(result.output)")
            }
            edit("--disable-task", at: at("2026-12-01 11:05"))
            edit("--enable-task", at: at("2026-12-01 11:45"))
            clock.now = at("2026-12-01 11:50")
            let reopened = makeScheduler(store, launcher, clock)
            await settle()
            expect(launcher.requests.isEmpty && reopened.runtime(job.id)?.anchor == at("2026-12-01 11:45")
                   && reopened.nextRun(job.id) == at("2026-12-01 12:15"), "offline enabling starts a new schedule at the edit time")
            clock.now = at("2026-12-01 12:20")
            let later = makeScheduler(store, launcher, clock)
            await settle()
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
            let scheduler = makeScheduler(store, launcher, clock)
            expect(scheduler.configError != nil && scheduler.runtime(job.id)?.current != nil, "startup cannot recover until config is valid")
            try store.save(TaskConfig(tasks: [job]))
            scheduler.reloadFromDisk()
            expect(scheduler.configError == nil && scheduler.runtime(job.id)?.current == nil
                   && history(scheduler, job.id).last?.status == .interrupted, "repair activates recovery for persisted claims")
            clock.now = at("2026-12-01 11:20")
            scheduler.evaluate(); await settle()
            expect(launcher.requests.count == 1, "future slots run after repairing startup damage")
        }

        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            try store.write(Data("{ \"version\": 1, \"tasks\": [ {\"name\": ".utf8), to: store.configURL)
            let scheduler = makeScheduler(store, launcher, clock)
            await settle()
            expect(scheduler.configError != nil && launcher.requests.isEmpty && scheduler.nextWake == nil, "damaged config runs nothing")
            expect(scheduler.configError?.backup.map { FileManager.default.fileExists(atPath: $0) } == true, "a copy of the damaged file is kept")
            expect((try? String(contentsOf: store.configURL, encoding: .utf8))?.contains("\"name\"") == true, "the original is not overwritten")
            do { try scheduler.add(task("New", .interval(minutes: 5))); expect(false, "editing a damaged config must fail") } catch {}
            try scheduler.resetBrokenConfig(backup: scheduler.configError?.backup)
            try scheduler.add(task("New", .interval(minutes: 5)))
            expect(scheduler.tasks.count == 1, "reset allows editing again")
            var info = stat()
            stat(store.configURL.path, &info)
            expect(info.st_mode & 0o777 == 0o600, "config is 0600")
            stat(store.directory.path, &info)
            expect(info.st_mode & 0o777 == 0o700, "folder is 0700")
            try store.write(Data("not json".utf8), to: store.stateURL)
            let fresh = makeScheduler(store, launcher, clock)
            expect(fresh.warning?.contains("damaged") == true && fresh.tasks.count == 1, "damaged state resets with a warning")
        }

        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            let scheduler = makeScheduler(store, launcher, clock)
            let job = task("New schedule", .interval(minutes: 5))
            try scheduler.add(job)
            clock.now = at("2026-12-01 11:05")
            scheduler.evaluate(); await settle()
            expect(scheduler.runtime(job.id)?.lastDueAt == clock.now, "old revision consumed its slot")
            clock.now = at("2026-12-01 10:05")
            let original = scheduler.tasks[0]
            var edited = original
            edited.schedule = .interval(minutes: 2)
            try scheduler.update(edited, original: original)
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
            let scheduler = makeScheduler(store, launcher, clock)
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
            let scheduler = makeScheduler(store, launcher, clock)
            expect(launcher.adopted.isEmpty && scheduler.runtime(job.id)?.current == nil && history(scheduler, job.id).isEmpty,
                   "the replacement has fresh runtime and never adopts the old run")
        }

        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            let job = task("Original generation", .interval(minutes: 5))
            let previous = makeScheduler(store, launcher, clock)
            try previous.add(job)
            let old = previous.tasks[0]
            let oldLog = store.logDirectory(old.id, creationID: old.creationID).appendingPathComponent("old.log")
            try store.write(Data("old".utf8), to: oldLog)
            _ = try store.modify(now: { clock.now }) { $0.tasks.removeAll() }
            let recreated = try store.modify(now: { clock.now }) { $0.tasks.append(job) }.tasks[0]
            let newLog = store.logDirectory(recreated.id, creationID: recreated.creationID).appendingPathComponent("new.log")
            try store.write(Data("new".utf8), to: newLog)
            let restarted = makeScheduler(store, launcher, clock)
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
            let scheduler = makeScheduler(store, launcher, clock)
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
            let scheduler = makeScheduler(store, launcher, clock)
            let unchanged = try Data(contentsOf: store.stateURL)
            expect(unchanged == damaged && scheduler.warning?.contains("verified") == true
                   && scheduler.nextWake == nil && launcher.adopted.isEmpty, "an unverified backup suspends scheduling and leaves live state in place")
            try FileManager.default.removeItem(at: copy)
            try FileManager.default.createSymbolicLink(at: copy, withDestinationURL: store.stateURL)
            scheduler.evaluate(retryState: true)
            let afterSymlink = try Data(contentsOf: store.stateURL)
            expect(afterSymlink == damaged && scheduler.warning?.contains("verified") == true && launcher.adopted.isEmpty,
                   "a symlink to the live file is not a backup of the damaged bytes")
            try FileManager.default.removeItem(at: copy)
            scheduler.evaluate(retryState: true)
            expect(launcher.adopted == [claim.pid!] && history(scheduler, other.id) == [valid],
                   "recovery resumes only after a verified backup and uses the preserved claim")
        }

        // 12. Network: waits, and starts anyway after the timeout with a note.
        for initiallyRequired in [true, false] {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00")), network = HeldNetwork()
            let scheduler = TaskScheduler(store: store, launcher: launcher, network: network, now: { clock.now })
            scheduler.start()
            var job = task("Fresh network setting", .interval(minutes: 5))
            job.needsNetwork = initiallyRequired
            try scheduler.add(job)
            _ = try store.modify(now: { clock.now }) { $0.tasks[0].needsNetwork.toggle() }
            clock.now += 300
            scheduler.evaluate()
            await settle()
            let waits = await network.count
            expect(waits == (initiallyRequired ? 0 : 1) && launcher.requests.count == (initiallyRequired ? 1 : 0),
                   "a due slot reconciles the latest network setting before deciding to wait")
            if !initiallyRequired {
                _ = try store.modify(now: { clock.now }) { $0.tasks[0].arguments = ["after wait"] }
                await network.allowFirst()
                await settle()
                expect(launcher.requests.map(\.argv) == [["/bin/echo", "after wait"]],
                       "the launch definition is checked again after the network wait")
            }
        }

        for edit in ["disable", "remove", "reschedule", "command", "manual"] {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00")), network = HeldNetwork()
            let scheduler = TaskScheduler(store: store, launcher: launcher, network: network, now: { clock.now })
            scheduler.start()
            var job = task("Pending configuration", .interval(minutes: 10))
            job.needsNetwork = true
            try scheduler.add(job)
            clock.now = clock.now.addingTimeInterval(edit == "manual" ? 1 : 600)
            if edit == "manual" { scheduler.runNow(job.id) } else { scheduler.evaluate() }
            await settle()
            let waiting = await network.count
            expect(waiting == 1, "the claimed run waits for its network")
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
            await settle()
            if edit == "command" || edit == "manual" {
                expect(launcher.requests.map(\.argv) == [["/bin/echo", "updated"]], "pending run uses latest argv")
            } else {
                expect(launcher.requests.isEmpty && !scheduler.isActive(job.id), "stale scheduled claim cannot launch after \(edit)")
            }
        }

        for reload in [true, false] {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00")), network = HeldNetwork()
            let scheduler = TaskScheduler(store: store, launcher: launcher, network: network, now: { clock.now })
            scheduler.start()
            var job = task("Pending", .interval(minutes: 30))
            job.needsNetwork = true
            try scheduler.add(job)
            scheduler.runNow(job.id)
            await settle()
            let waiting = await network.count
            expect(waiting == 1 && scheduler.status(job.id) == .waitingForNetwork, "run is held before spawning")
            try store.write(Data("{bad".utf8), to: store.configURL)
            if reload {
                scheduler.reloadFromDisk()
                expect(!scheduler.isActive(job.id), "reload immediately cancels the pending start")
            }
            await network.allowFirst()
            await settle()
            expect(launcher.requests.isEmpty && history(scheduler, job.id).last?.status == .stopped
                   && scheduler.configError != nil, "broken disk config prevents spawning with or without a reload")
        }

        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00")), network = HeldNetwork()
            let scheduler = TaskScheduler(store: store, launcher: launcher, network: network, now: { clock.now })
            scheduler.start()
            var job = task("Reused ID", .interval(minutes: 30))
            job.needsNetwork = true
            try scheduler.add(job)
            scheduler.runNow(job.id); await settle()
            try scheduler.delete(scheduler.tasks.first { $0.id == job.id }!)
            try scheduler.add(job)
            scheduler.runNow(job.id); await settle()
            let waiting = await network.count
            expect(waiting == 2, "both network callbacks are pending")
            await network.allowFirst()
            await settle()
            expect(scheduler.status(job.id) == .waitingForNetwork && launcher.requests.isEmpty,
                   "the removed task's callback leaves the new task waiting")
            await network.allowFirst()
            await settle()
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
            let scheduler = makeScheduler(store, launcher, clock)
            scheduler.runNow(job.id)
            await settle()
            expect(scheduler.warning?.contains("Could not read state.json") == true
                   && scheduler.nextWake == nil && launcher.requests.isEmpty, "unreadable state blocks runs and reports a read error")
            expect(chmod(store.stateURL.path, 0o600) == 0, "restore state readability")
            let preserved = try Data(contentsOf: store.stateURL)
            expect(preserved == original, "unreadable state was not replaced")
            clock.now = clock.now.addingTimeInterval(300)
            scheduler.evaluate(retryState: true)
            await settle()
            expect(scheduler.warning == nil && scheduler.nextWake != nil && launcher.requests.count == 1,
                   "waking after the state is readable again activates scheduling and catches up")
        }

        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            let scheduler = makeScheduler(store, launcher, clock, online: false)
            var job = task("Net", .daily(hour: 12, minute: 0))
            job.needsNetwork = true
            try scheduler.add(job)
            clock.now = at("2026-12-01 12:00:01")
            scheduler.evaluate(); await settle()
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
            scheduler.start(watchingConfig: true)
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
            try scheduler.update(edited, original: original)
            for _ in 0..<4 { await settle() }
            expect(changes == previousChanges + 1, "a scheduler config write is applied once")
        }

        // 13. Launch failure shows in the indicator; environment and argv are passed as given.
        for failClaim in [true, false] {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(at("2026-12-01 11:00"))
            let scheduler = makeScheduler(store, launcher, clock)
            let job = task("Write barrier", .interval(minutes: 30))
            try scheduler.add(job)
            func blockSave() throws {
                try FileManager.default.removeItem(at: store.stateURL)
                try FileManager.default.createDirectory(at: store.stateURL, withIntermediateDirectories: false)
            }
            if failClaim { try blockSave() } else { launcher.afterSpawn = blockSave }
            scheduler.runNow(job.id)
            await settle()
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
            let scheduler = makeScheduler(store, launcher, clock)
            let job = task("Broken tool", .daily(hour: 12, minute: 0))
            try scheduler.add(job)
            clock.now = at("2026-12-01 12:00:01")
            scheduler.evaluate(); await settle()
            expect(history(scheduler, job.id).last?.status == .launchFailed && scheduler.failedTaskNames == ["Broken tool"], "launch failure recorded")
            launcher.failLaunch = false
            scheduler.runNow(job.id); await settle()
            expect(scheduler.failedTaskNames.isEmpty, "a later success clears the indicator")
            expect(launcher.requests[0].argv == ["/bin/echo", "hi"], "argv passed without a shell")
            expect(launcher.requests[0].environment["PROCESSES_TASK_RUN"] == "\(job.id)/\(launcher.requests[0].runID)", "run marker set")
            // A clock moved far back does not silence the task for days.
            clock.now = at("2026-11-20 09:00")
            scheduler.evaluate()
            expect(scheduler.nextWake == at("2026-11-20 12:00"), "clock moved back: next run is today, not after the old date")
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

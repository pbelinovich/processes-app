import Foundation

// Which finished attempts produce a notification: failures, recovery, user stops, coalescing and the setting.
// A fake notifier records deliveries; nothing is posted to the Notification Center.

func expect(_ condition: Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
    if !condition { fatalError("FAIL: \(message)", file: file, line: line) }
}

@MainActor
final class RecordingNotifier: TaskNotifier {
    var delivered: [TaskNotification] = []
    func deliver(_ notification: TaskNotification) { delivered.append(notification) }
}

@MainActor
final class Harness {
    let notifier = RecordingNotifier()
    var enabled = true
    var flushes: [@MainActor () -> Void] = []
    var stopped: Set<String> = []
    var config = TaskConfig()
    var state = TaskStateFile()
    lazy var monitor = TaskNotificationMonitor(notifier: notifier, isEnabled: { [unowned self] in self.enabled },
                                               scheduleFlush: { [unowned self] in self.flushes.append($0) })
    private var counter = 0

    @discardableResult
    func addTask(_ name: String) -> String {
        let task = TaskDefinition(id: name.lowercased().replacingOccurrences(of: " ", with: "-"), name: name, workingDirectory: "/tmp",
                                  schedule: .interval(minutes: 60), creationID: UUID())
        config.tasks.append(task)
        state.tasks[task.id] = TaskRuntimeState(for: task, fallbackAnchor: Date(timeIntervalSince1970: 1_800_000_000))
        return task.id
    }

    @discardableResult
    func finish(_ id: String, _ status: RunStatus, exit: Int32? = nil, summary: String? = nil, trigger: RunTrigger = .scheduled) -> String {
        counter += 1
        let runID = "run\(counter)"
        state.tasks[id]!.append(RunRecord(id: runID, trigger: trigger, startedAt: Date(timeIntervalSince1970: 1_800_000_000 + Double(counter)),
                                          duration: 1, status: status, exitCode: exit, summary: summary))
        return runID
    }

    func publish(recovered: Set<String> = []) {
        monitor.update(config: config, state: state, recovered: recovered, stoppedByUser: { [stopped] in stopped.contains($0) })
    }

    /// Runs the coalescing delay and returns what was delivered during it.
    func flush() -> [TaskNotification] {
        let pending = flushes
        flushes = []
        let before = notifier.delivered.count
        pending.forEach { $0() }
        return Array(notifier.delivered[before...])
    }
}

struct NoLauncher: TaskLauncher {
    func launch(_ request: LaunchRequest) throws -> any RunningTask { throw LaunchFailure(message: "checks never launch") }
    func adopt(pid: pid_t, seconds: UInt64, microseconds: UInt64, timeout: TimeInterval, logURL: URL?, marker: String?) -> (any RunningTask)? { nil }
}

struct Online: NetworkWaiter { func waitForNetwork(timeout: TimeInterval) async -> Bool { true } }

@main
enum TaskNotificationChecks {
    @MainActor
    static func main() async throws {
        // End to end with the scheduler: a claim left by a previous instance is closed as Interrupted and announced.
        do {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("processes-notify-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let store = TaskStore(directory: directory)
            try store.prepareDirectory(directory)
            let task = TaskDefinition(id: "nightly", name: "Nightly", executable: "/usr/bin/true", workingDirectory: "/tmp",
                                      schedule: .interval(minutes: 600), creationID: UUID())
            try store.save(TaskConfig(tasks: [task]))
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            var runtime = TaskRuntimeState(for: task, fallbackAnchor: now.addingTimeInterval(-60))
            runtime.current = CurrentRun(runID: "left-behind", trigger: .scheduled, claimedAt: now.addingTimeInterval(-30))
            try store.save(TaskStateFile(tasks: [task.id: runtime]))
            let scheduler = TaskScheduler(store: store, launcher: NoLauncher(), network: Online(), now: { now })
            await scheduler.start()
            let notifier = RecordingNotifier()
            var flushes: [@MainActor () -> Void] = []
            let monitor = TaskNotificationMonitor(notifier: notifier, isEnabled: { true }, scheduleFlush: { flushes.append($0) })
            monitor.update(from: scheduler)
            flushes.forEach { $0() }
            expect(scheduler.recoveredRunIDs == ["left-behind"], "the scheduler reports runs it closed during recovery")
            expect(notifier.delivered.count == 1 && notifier.delivered[0].title == "Nightly" &&
                   notifier.delivered[0].body.hasPrefix("Interrupted"), "the recovered run is announced: \(notifier.delivered)")
            monitor.update(from: scheduler)
            expect(flushes.count == 1, "it is announced only once")
            print("PASS: the scheduler's startup recovery reaches the notifier")
        }

        // History present at the first observation is never announced; later failures are.
        do {
            let h = Harness()
            let backup = h.addTask("Backup photos")
            h.finish(backup, .failed, exit: 1)
            h.publish()
            expect(h.flushes.isEmpty && h.monitor.pending.isEmpty, "existing history is a baseline")
            for status: RunStatus in [.failed, .timedOut, .interrupted, .launchFailed] {
                h.finish(backup, status, exit: status == .failed ? 3 : nil, summary: status == .failed ? "disk full" : nil)
                h.publish()
                let sent = h.flush()
                expect(sent.count == 1 && sent[0].title == "Backup photos" && sent[0].taskID == backup, "\(status) notifies once: \(sent)")
                h.publish()
                expect(h.flushes.isEmpty, "republishing the same state notifies nothing")
            }
            print("PASS: Failed, Timed out, Interrupted and Could not start notify once per attempt")

            h.finish(backup, .failed, exit: 3, summary: "disk full")
            h.publish()
            let failed = h.flush()
            expect(failed.first?.body == "Failed: exit 3\ndisk full", "body is the result label and STATUS summary: \(failed)")
            expect(failed.first?.identifier.hasPrefix("task-run-") == true, "one identifier per attempt")

            for status: RunStatus in [.skipped, .stopped] {
                h.finish(backup, status)
                h.publish()
                expect(h.flushes.isEmpty, "\(status) does not notify")
            }
            let first = h.finish(backup, .succeeded)
            h.publish()
            let recovered = h.flush()
            expect(recovered.count == 1 && recovered[0].body == "Backup photos is back to normal." && recovered[0].taskID == backup,
                   "success after a failure (skips and user stops in between) reports recovery: \(recovered)")
            expect(recovered[0].identifier == "task-run-\(first)", "recovery identifier is the attempt")
            h.finish(backup, .succeeded)
            h.publish()
            expect(h.flushes.isEmpty, "a second success is quiet")
            print("PASS: a task that succeeds again after failing is reported back to normal once")
        }

        // Runs the person stopped are not failures, even when an adopted stop ends Interrupted.
        do {
            let h = Harness()
            let id = h.addTask("Sync")
            h.publish()
            let runID = "manual-stop"
            h.stopped.insert(runID)
            h.state.tasks[id]!.append(RunRecord(id: runID, trigger: .manual, startedAt: Date(timeIntervalSince1970: 1_800_000_100),
                                                duration: 1, status: .interrupted))
            h.publish()
            expect(h.flushes.isEmpty, "a stopped adopted run reported Interrupted does not notify")
            h.finish(id, .succeeded)
            h.publish()
            expect(h.flushes.isEmpty, "success after a user stop is not a recovery")
            h.finish(id, .failed, exit: 1, trigger: .manual)
            h.publish()
            expect(h.flush().count == 1, "a manual run that fails by itself notifies")
            print("PASS: user-stopped runs neither notify nor count as failures to recover from")
        }

        // Startup recovery: runs closed as Interrupted for the previous app instance are announced.
        do {
            let h = Harness()
            let id = h.addTask("Report")
            h.finish(id, .failed, exit: 1)
            let interrupted = h.finish(id, .interrupted, summary: "The app stopped during this run; its outcome is unknown.")
            h.publish(recovered: [interrupted])
            let sent = h.flush()
            expect(sent.count == 1 && sent[0].body.hasPrefix("Interrupted\n"), "a run interrupted by the previous app instance notifies: \(sent)")
            print("PASS: runs interrupted while the app was not running are reported at launch")
        }

        // Coalescing: more than three tasks failing together become one summary.
        do {
            let h = Harness()
            let ids = (1...5).map { h.addTask("Task \($0)") }
            h.publish()
            for id in ids.prefix(2) { h.finish(id, .timedOut) }
            h.publish()
            for id in ids.dropFirst(2) { h.finish(id, .timedOut) }
            h.publish()
            expect(h.flushes.count == 1, "one delayed flush per batch")
            let sent = h.flush()
            expect(sent.count == 1 && sent[0].title == "5 tasks failed" && sent[0].taskID == nil &&
                   sent[0].body == "Task 1, Task 2, Task 3, Task 4, Task 5", "five failures after wake are one summary: \(sent)")
            for id in ids.prefix(3) { h.finish(id, .failed, exit: 1) }
            h.publish()
            expect(h.flush().count == 3, "three failures stay individual")
            for id in ids.prefix(3) { h.finish(id, .succeeded) }
            h.publish()
            let back = h.flush()
            expect(back.count == 3 && back.allSatisfy { $0.body.hasSuffix("is back to normal.") }, "three recoveries stay individual")
            for id in ids { h.finish(id, .launchFailed) }
            h.publish()
            _ = h.flush()
            for id in ids { h.finish(id, .succeeded) }
            h.publish()
            let summary = h.flush()
            expect(summary.count == 1 && summary[0].title == "5 tasks are back to normal", "many recoveries are one summary: \(summary)")
            print("PASS: many results at once are coalesced into one summary notification")
        }

        // The setting turns everything off, including results collected before it changed.
        do {
            let h = Harness()
            let id = h.addTask("Cleanup")
            h.publish()
            h.enabled = false
            h.finish(id, .failed, exit: 1)
            h.publish()
            expect(h.flushes.isEmpty && h.monitor.pending.isEmpty, "nothing is queued with the setting off")
            h.enabled = true
            h.publish()
            expect(h.flushes.isEmpty, "turning it back on does not replay earlier results")
            h.finish(id, .failed, exit: 1)
            h.publish()
            h.enabled = false
            expect(h.flush().isEmpty, "turning it off before delivery drops the queued result")
            h.enabled = true
            // A task replaced with the same id starts a new baseline.
            let replaced = TaskDefinition(id: id, name: "Cleanup", workingDirectory: "/tmp", schedule: .interval(minutes: 60), creationID: UUID())
            h.config.tasks = [replaced]
            var runtime = TaskRuntimeState(for: replaced, fallbackAnchor: Date(timeIntervalSince1970: 1_800_000_000))
            runtime.append(RunRecord(id: "old-generation", trigger: .scheduled, startedAt: Date(timeIntervalSince1970: 1_800_000_000),
                                     duration: 0, status: .failed))
            h.state.tasks[id] = runtime
            h.publish()
            expect(h.flushes.isEmpty, "a new generation's existing history is a baseline")
            print("PASS: the Notify about failed tasks setting suppresses notifications")
        }

        expect(TaskNotificationSetting.isEnabled(UserDefaults(suiteName: "processes-checks-\(UUID().uuidString)")!),
               "notifications default to on")
        expect(!SystemTaskNotifier.isAvailable && SystemTaskNotifier(onOpen: { _ in }) == nil,
               "outside an app bundle the system notifier is unavailable instead of crashing")
        print("PASS: notifications default on and stay inert outside the app bundle")
    }
}

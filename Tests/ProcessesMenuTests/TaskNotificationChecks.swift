import Foundation
import Testing
@testable import ProcessesMenu

// Which finished attempts produce a notification: failures, recovery, user stops, coalescing and the setting.
// A fake notifier records deliveries; nothing is posted to the Notification Center.

@MainActor
private final class RecordingNotifier: TaskNotifier {
    var delivered: [TaskNotification] = []
    func deliver(_ notification: TaskNotification) { delivered.append(notification) }
}

@MainActor
private final class Harness {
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
    func finish(_ id: String, _ status: RunStatus, exit: Int32? = nil, summary: String? = nil, trigger: RunTrigger = .scheduled,
                retry: RetryAttempt? = nil, retryAhead: RetryAttempt? = nil) -> String {
        counter += 1
        let runID = "run\(counter)"
        let date = Date(timeIntervalSince1970: 1_800_000_000 + Double(counter))
        state.tasks[id]!.append(RunRecord(id: runID, trigger: retry == nil ? trigger : .retry, startedAt: date,
                                          duration: 1, status: status, exitCode: exit, summary: summary, retry: retry))
        state.tasks[id]!.pendingRetry = retryAhead.map { PendingRetry(at: date.addingTimeInterval(300), attempt: $0) }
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

private struct NoLauncher: TaskLauncher {
    func launch(_ request: LaunchRequest) throws -> any RunningTask { throw LaunchFailure(message: "checks never launch") }
    func adopt(pid: pid_t, seconds: UInt64, microseconds: UInt64, timeout: TimeInterval, logURL: URL?, marker: String?) -> (any RunningTask)? { nil }
}

private struct Online: NetworkWaiter { func waitForNetwork(timeout: TimeInterval) async -> Bool { true } }


@Suite(.serialized) @MainActor
struct TaskNotificationChecks {
    /// The scheduler's startup recovery reaches the notifier.
    @Test func startupRecoveryReachesNotifier() async throws {
        // End to end with the scheduler: a claim left by a previous instance is closed as Interrupted and announced.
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
    }

    /// History present at the first observation is never announced; each failure kind notifies once. Returns the task id.
    @discardableResult
    private func checkFailuresNotifyOnce(_ h: Harness) -> String {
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
        return backup
    }

    /// Failed, Timed out, Interrupted and Could not start notify once per attempt.
    @Test func failuresNotifyOncePerAttempt() {
        checkFailuresNotifyOnce(Harness())
    }

    /// A task that succeeds again after failing is reported back to normal once.
    @Test func recoveryReportedOnce() {
        let h = Harness()
        let backup = checkFailuresNotifyOnce(h)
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
        expect(recovered.first?.identifier == "task-run-\(first)", "recovery identifier is the attempt")
        h.finish(backup, .succeeded)
        h.publish()
        expect(h.flushes.isEmpty, "a second success is quiet")
    }

    /// User-stopped runs neither notify nor count as failures to recover from.
    @Test func userStoppedRunsAreQuiet() {
        // Runs the person stopped are not failures, even when an adopted stop ends Interrupted.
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
    }

    /// Runs interrupted while the app was not running are reported at launch.
    @Test func interruptedWhileNotRunningReportedAtLaunch() {
        // Startup recovery: runs closed as Interrupted for the previous app instance are announced.
        let h = Harness()
        let id = h.addTask("Report")
        h.finish(id, .failed, exit: 1)
        let interrupted = h.finish(id, .interrupted, summary: "The app stopped during this run; its outcome is unknown.")
        h.publish(recovered: [interrupted])
        let sent = h.flush()
        expect(sent.count == 1 && sent[0].body.hasPrefix("Interrupted\n"), "a run interrupted by the previous app instance notifies: \(sent)")
    }

    /// Many results at once are coalesced into one summary notification.
    @Test func manyResultsCoalesce() {
        // Coalescing: more than three tasks failing together become one summary.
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
    }

    /// The Notify about failed tasks setting suppresses notifications.
    @Test func settingSuppressesNotifications() {
        // The setting turns everything off, including results collected before it changed.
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
    }

    /// Notifications default on and stay inert outside the app bundle.
    @Test func defaultOnAndInertOutsideBundle() throws {
        let suite = "processes-checks-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        expect(TaskNotificationSetting.isEnabled(defaults), "notifications default to on")
        expect(!SystemTaskNotifier.isAvailable && SystemTaskNotifier(onOpen: { _ in }) == nil,
               "outside an app bundle the system notifier is unavailable instead of crashing")
    }

    /// TASK-R8-4: failures followed by a retry are held back; only the last failure of the chain is announced.
    @Test func onlyFinalFailureOfRetryChainNotifies() {
        let h = Harness()
        let id = h.addTask("Upload")
        h.publish()
        h.finish(id, .failed, exit: 1, retryAhead: RetryAttempt(number: 1, total: 2))
        h.publish()
        expect(h.flushes.isEmpty, "a failure with a retry pending is not announced")
        h.finish(id, .launchFailed, retry: RetryAttempt(number: 1, total: 2), retryAhead: RetryAttempt(number: 2, total: 2))
        h.publish()
        expect(h.flushes.isEmpty, "a failed retry with another retry pending is not announced")
        h.finish(id, .failed, exit: 7, summary: "remote busy", retry: RetryAttempt(number: 2, total: 2))
        h.publish()
        let sent = h.flush()
        expect(sent.count == 1 && sent[0].body == "Failed: exit 7 after 2 retries\nremote busy",
               "the final failure of the chain is announced once, with the retry count: \(sent)")
        h.finish(id, .succeeded)
        h.publish()
        let back = h.flush()
        expect(back.count == 1 && back[0].body == "Upload is back to normal.", "success after the announced failure: \(back)")
    }

    /// TASK-R8-4: a task that recovers within its retry chain sends nothing: no failure, no “back to normal”.
    @Test func recoveryWithinRetryChainIsQuiet() {
        let h = Harness()
        let id = h.addTask("Fetch")
        h.publish()
        h.finish(id, .failed, exit: 1, retryAhead: RetryAttempt(number: 1, total: 3))
        h.publish()
        h.state.tasks[id]!.pendingRetry = nil
        h.state.tasks[id]!.current = CurrentRun(runID: "claimed", trigger: .retry, claimedAt: Date(timeIntervalSince1970: 1_800_000_200),
                                                retry: RetryAttempt(number: 1, total: 3))
        h.publish()
        expect(h.flushes.isEmpty, "a claimed retry (waiting for network, preparing, running) still holds the failure")
        h.state.tasks[id]!.current = nil
        h.finish(id, .succeeded, retry: RetryAttempt(number: 1, total: 3))
        h.publish()
        expect(h.flushes.isEmpty && h.monitor.pending.isEmpty, "a successful retry after an unannounced failure is quiet")
        h.finish(id, .succeeded)
        h.publish()
        expect(h.flushes.isEmpty, "later successes are quiet too")
    }

    /// TASK-R8-4: a held failure is announced when its retry is dropped without running; a newer attempt speaks for itself.
    @Test func droppedRetryAnnouncesHeldFailure() {
        let h = Harness()
        let id = h.addTask("Sync")
        h.publish()
        h.finish(id, .failed, exit: 4, retryAhead: RetryAttempt(number: 1, total: 3))
        h.publish()
        expect(h.flushes.isEmpty, "held while the retry is pending")
        h.state.tasks[id]!.pendingRetry = nil
        h.publish()
        let sent = h.flush()
        expect(sent.count == 1 && sent[0].body == "Failed: exit 4", "an edit, disable or battery drop of the retry announces the failure: \(sent)")
        h.publish()
        expect(h.flushes.isEmpty, "announced once")
        h.finish(id, .failed, exit: 5, retryAhead: RetryAttempt(number: 1, total: 3))
        h.publish()
        h.finish(id, .succeeded, trigger: .manual)
        h.publish()
        expect(h.flushes.isEmpty, "Run now superseding the retry: the held failure stays unannounced and success is quiet")
    }
}

#if PROCESS_UI_CHECKS
import Foundation
import Darwin

/// A running run that never touches a real process.
final class FixtureRun: RunningTask, @unchecked Sendable {
    let pid: pid_t = 92_001
    let pidStartSeconds: UInt64 = 1
    let pidStartMicroseconds: UInt64 = 1
    private var waiters: [CheckedContinuation<RunOutcome, Never>] = []
    private let tailLock = NSLock()
    private var lines = ["12:00:01   Fetching notes…", "12:00:03   142 notes, 3 changed", "12:00:04   Uploading attachments (2/5)",
                         "12:00:09 ! warning: slow response from storage", "12:00:12   Uploading attachments (5/5)"]
    func tail(_ count: Int) -> [String] {
        tailLock.withLock { Array(lines.suffix(count)) }
    }
    func replaceTail(_ lines: [String]) { tailLock.withLock { self.lines = lines } }
    func resume() {}
    func stop() {}
    func waitForExit() async -> RunOutcome { await withCheckedContinuation { waiters.append($0) } }
}

struct FixtureLauncher: TaskLauncher {
    var run = FixtureRun()
    func launch(_ request: LaunchRequest) throws -> any RunningTask { throw LaunchFailure(message: "Fixtures never launch") }
    func findUnstarted(argv: [String], claimedAt: Date) -> (pid: pid_t, seconds: UInt64, microseconds: UInt64)? { nil }
    func isSuspended(pid: pid_t, seconds: UInt64, microseconds: UInt64) -> Bool { false }
    func discard(pid: pid_t, seconds: UInt64, microseconds: UInt64) {}
    func adopt(pid: pid_t, seconds: UInt64, microseconds: UInt64, timeout: TimeInterval, logURL: URL?) -> (any RunningTask)? { run }
}

struct FixtureNetwork: NetworkWaiter {
    func waitForNetwork(timeout: TimeInterval) async -> Bool { true }
}

enum UITaskFixtures {
    /// Writes tasks.json/state.json into `directory` and returns a started scheduler over them.
    @MainActor
    static func scheduler(in directory: URL, now: Date = Date(), run: FixtureRun = FixtureRun(),
                          network: any NetworkWaiter = FixtureNetwork()) throws -> TaskScheduler {
        let store = TaskStore(directory: directory)
        func record(_ status: RunStatus, hoursAgo: Double, duration: TimeInterval, exit: Int32? = 0, summary: String? = nil,
                    trigger: RunTrigger = .scheduled, log: String? = nil) -> RunRecord {
            RunRecord(id: UUID().uuidString, slot: now.addingTimeInterval(-hoursAgo * 3600), trigger: trigger,
                      startedAt: now.addingTimeInterval(-hoursAgo * 3600), duration: duration, status: status,
                      exitCode: status == .skipped ? nil : exit, summary: summary, logPath: log)
        }
        let logDir = store.logDirectory("report")
        try TaskStore.prepareDirectory(logDir)
        let log = logDir.appendingPathComponent("20261201-120000-fixture.log")
        try store.write(Data("""
        # Processes task “Daily report”, run fixture
        2026-12-01 12:00:00.112 out Collecting yesterday's numbers
        2026-12-01 12:00:14.530 out Rendering report.pdf
        2026-12-01 12:00:39.004 err note: 2 charts use cached data
        2026-12-01 12:00:41.218 out STATUS: report sent to 3 recipients
        # finished 2026-12-01 12:00:41.300 after 41.2 s: succeeded, exit 0
        """.utf8), to: log)

        var report = TaskDefinition(name: "Daily report", executable: "/opt/homebrew/bin/gh",
                                    arguments: ["workflow", "run", "report.yml", "--ref", "main"],
                                    workingDirectory: "~/projects/reports", schedule: .daily(hour: 12, minute: 0))
        report.id = "report"
        report.needsNetwork = true
        var sync = TaskDefinition(name: "Sync notes", mode: .shell, script: "./sync.sh --quiet && echo \"STATUS: synced\"",
                                  workingDirectory: "~/notes", schedule: .interval(minutes: 120))
        sync.id = "sync"
        var backup = TaskDefinition(name: "Backup photos", executable: "/usr/bin/rsync", arguments: ["-a", "~/Pictures/", "/Volumes/Backup/Pictures/"],
                                    workingDirectory: "~", schedule: .weekly(weekdays: [2, 4, 6], hour: 9, minute: 30))
        backup.id = "backup"
        backup.timeoutMinutes = 120
        var clean = TaskDefinition(name: "Clean caches", executable: "/bin/rm", arguments: ["-rf", "~/Library/Caches/fixture"],
                                   workingDirectory: "~", schedule: .interval(minutes: 1440))
        clean.id = "clean"
        clean.enabled = false
        var export = TaskDefinition(name: "Long export", executable: "/usr/local/bin/exporter", arguments: ["--all"],
                                    workingDirectory: "~/exports", schedule: .daily(hour: 3, minute: 0))
        export.id = "export"
        export.catchUpLimitHours = 6
        try store.save(TaskConfig(tasks: [report, sync, backup, clean, export]))

        let anchor = now.addingTimeInterval(-30 * 86_400)
        var states: [String: TaskRuntimeState] = [:]
        var reportState = TaskRuntimeState(anchor: anchor)
        for day in stride(from: 8.0, through: 1.0, by: -1) {
            reportState.append(record(.succeeded, hoursAgo: day * 24 + 2, duration: 38 + day, summary: "report sent to 3 recipients"))
        }
        reportState.append(record(.succeeded, hoursAgo: 0.05, duration: 41, summary: "report sent to 3 recipients", trigger: .catchUp, log: log.path))
        reportState.lastDueAt = now.addingTimeInterval(-0.05 * 3600)
        states["report"] = reportState
        var syncState = TaskRuntimeState(anchor: anchor)
        syncState.append(record(.succeeded, hoursAgo: 2, duration: 18, summary: "synced"))
        syncState.current = CurrentRun(runID: "live", slot: now.addingTimeInterval(-42), trigger: .scheduled,
                                       claimedAt: now.addingTimeInterval(-42), startedAt: now.addingTimeInterval(-42),
                                       pid: 92_001, pidStartSeconds: 1, pidStartMicroseconds: 1)
        syncState.lastDueAt = now.addingTimeInterval(-42)
        states["sync"] = syncState
        var backupState = TaskRuntimeState(anchor: anchor)
        backupState.append(record(.succeeded, hoursAgo: 72, duration: 640))
        backupState.append(record(.failed, hoursAgo: 26, duration: 3, exit: 23, summary: "/Volumes/Backup is not mounted"))
        states["backup"] = backupState
        var cleanState = TaskRuntimeState(anchor: anchor)
        cleanState.append(record(.succeeded, hoursAgo: 50, duration: 1))
        cleanState.append(record(.skipped, hoursAgo: 26, duration: 0, summary: "Overdue by 9 h, more than the 6 h catch-up limit."))
        states["clean"] = cleanState
        var exportState = TaskRuntimeState(anchor: anchor)
        exportState.append(record(.timedOut, hoursAgo: 10, duration: 900, exit: nil))
        states["export"] = exportState
        // Nothing is due at `now`, so the fixture never tries to launch.
        for key in states.keys { states[key]?.lastDueAt = now }
        try store.save(TaskStateFile(tasks: states))

        let scheduler = TaskScheduler(store: store, launcher: FixtureLauncher(run: run), network: network, now: { now })
        scheduler.start()
        return scheduler
    }
}
#endif

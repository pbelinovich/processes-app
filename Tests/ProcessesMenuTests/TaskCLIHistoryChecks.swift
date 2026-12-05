import Foundation
import Darwin
import Testing
@testable import ProcessesMenu

// `--history` and `--log`: output, run selection, error cases, and that they only read
// (no file is created or changed, and a held config lock does not block them). Nothing is launched.

/// A temporary store with two tasks, a history of finished runs, a run in progress and their logs.
private final class HistoryFixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("processes-history-\(UUID().uuidString)")
    let store: TaskStore
    let backup = TaskDefinition(id: "backup", name: "Backup photos", executable: "/usr/bin/false", workingDirectory: "/tmp",
                                schedule: .interval(minutes: 60), creationID: UUID())
    let fresh = TaskDefinition(id: "fresh", name: "Fresh", executable: "/usr/bin/true", workingDirectory: "/tmp",
                               schedule: .daily(hour: 3, minute: 0), creationID: UUID())
    let base = Date(timeIntervalSince1970: 1_800_000_000)
    private(set) var firstLog = ""
    private(set) var failedLog = ""

    init() throws {
        store = TaskStore(directory: directory)
        try store.prepareDirectory(directory)
        try store.save(TaskConfig(tasks: [backup, fresh]))

        let logs = store.logDirectory(backup.id, creationID: backup.creationID)
        try store.prepareDirectory(store.logsURL)
        try store.prepareDirectory(logs)
        firstLog = try writeLog("aaa111", lines: 5, prefix: "first")
        failedLog = try writeLog("bbb222", lines: 120, prefix: "failed")
        let currentLog = try writeLog("ddd444", lines: 3, prefix: "current")
        var runtime = TaskRuntimeState(for: backup, fallbackAnchor: base)
        runtime.append(RunRecord(id: "aaa111", trigger: .scheduled, startedAt: base, duration: 2, status: .succeeded,
                                 exitCode: 0, summary: "12 photos", logPath: firstLog))
        runtime.append(RunRecord(id: "bbb222", trigger: .manual, startedAt: base.addingTimeInterval(3600), duration: 75, status: .failed,
                                 exitCode: 1, summary: "disk full", logPath: failedLog))
        runtime.append(RunRecord(id: "ccc333", trigger: .catchUp, startedAt: base.addingTimeInterval(7200), duration: 0, status: .skipped,
                                 summary: "Skipped 2 slots while the previous run was in progress.", skippedCount: 2))
        runtime.append(RunRecord(id: "eee555", trigger: .scheduled, startedAt: base.addingTimeInterval(9000), duration: 1, status: .failed,
                                 signal: 9, logPath: logs.appendingPathComponent("removed.log").path))
        runtime.current = CurrentRun(runID: "ddd444", trigger: .scheduled, claimedAt: base.addingTimeInterval(10_800),
                                     startedAt: base.addingTimeInterval(10_801), logPath: currentLog)
        try store.save(TaskStateFile(tasks: [backup.id: runtime, fresh.id: TaskRuntimeState(for: fresh, fallbackAnchor: base)]))
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    private func writeLog(_ runID: String, lines: Int, prefix: String) throws -> String {
        let url = store.runLogURL(taskID: backup.id, creationID: backup.creationID, runID: runID, startedAt: base)
        let text = "# header \(runID)\n" + (1...lines).map { "\(prefix) line \($0)" }.joined(separator: "\n") + "\n"
        try store.write(Data(text.utf8), to: url)
        return url.path
    }

    func cli(_ arguments: String...) -> TaskCLI.Result {
        TaskCLI.run(["ProcessesMenu"] + arguments, environment: TaskCLI.Environment(store: store, isAppRunning: { true }))
    }

    func files() -> [String: (Data, timespec)] {
        let names = (try? FileManager.default.subpathsOfDirectory(atPath: directory.path)) ?? []
        var result: [String: (Data, timespec)] = [:]
        for name in names {
            let path = directory.appendingPathComponent(name).path
            var info = stat()
            lstat(path, &info)
            result[name] = ((try? Data(contentsOf: URL(fileURLWithPath: path))) ?? Data(), info.st_mtimespec)
        }
        return result
    }

    func same(_ lhs: [String: (Data, timespec)], _ rhs: [String: (Data, timespec)]) -> Bool {
        lhs.count == rhs.count && lhs.allSatisfy { key, value in
            guard let other = rhs[key] else { return false }
            return value.0 == other.0 && value.1.tv_sec == other.1.tv_sec && value.1.tv_nsec == other.1.tv_nsec
        }
    }

    /// Holds the edit lock as a concurrent writer would; returns the descriptor to release.
    func holdConfigLock() -> Int32 {
        let lockFD = open(directory.appendingPathComponent(".tasks.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        expect(lockFD >= 0 && flock(lockFD, LOCK_EX) == 0, "test holds the config lock")
        return lockFD
    }

    func releaseConfigLock(_ lockFD: Int32) {
        flock(lockFD, LOCK_UN)
        close(lockFD)
    }
}

@Suite(.serialized)
struct TaskCLIHistoryChecks {
    private func checkHistory(_ f: HistoryFixture) throws {
        let text = f.cli("--history", "backup")
        expect(text.code == 0, "history succeeds: \(text)")
        let lines = text.output.components(separatedBy: "\n")
        try #require(lines.count > 3, "history has lines: \(text.output)")
        expect(lines[0] == "Backup photos (backup): 5 runs, newest first", "history heading: \(lines[0])")
        expect(lines[1].hasPrefix("0. Running · ") && lines[1].hasSuffix("· scheduled · run ddd444"), "run in progress first: \(lines[1])")
        expect(lines[3].hasPrefix("1. Failed: signal 9 · "), "newest finished run is index 1: \(lines[3])")
        expect(text.output.contains("2. Skipped ×2 · ") && text.output.contains("catch-up · run ccc333"), "skips keep their count and trigger, labelled as in the app")
        expect(text.output.contains("3. Failed: exit 1 · ") && text.output.contains("· 1 min 15 s · manual · run bbb222\n   disk full\n   log: \(f.failedLog)"),
               "failed run shows duration, trigger, summary and log: \(text.output)")
        expect(lines.last?.hasPrefix("   log: \(f.firstLog)") == true, "oldest run last")

        let limited = f.cli("--history", "backup", "--limit", "2", "--json")
        expect(limited.code == 0, "json history succeeds: \(limited)")
        let runs = try #require(try JSONSerialization.jsonObject(with: Data(limited.output.utf8)) as? [[String: Any]])
        try #require(runs.count == 2, "limit counts the run in progress")
        expect(runs.count == 2 && runs[0]["status"] as? String == "running" && runs[0]["index"] as? Int == 0
               && runs[0]["phase"] as? String == "running", "limit counts the run in progress")
        expect(runs[1]["status"] as? String == "failed" && runs[1]["signal"] as? Int == 9 && runs[1]["result"] as? String == "Failed: signal 9" &&
               runs[1]["durationSeconds"] as? Int == 1 && runs[1]["trigger"] as? String == "scheduled", "json fields: \(runs[1])")
        expect(f.cli("--json", "--history", "backup").code == 2, "the command comes first")
        let full = try #require(try JSONSerialization.jsonObject(with: Data(f.cli("--history", "backup", "--json").output.utf8)) as? [[String: Any]])
        try #require(full.count == 5, "full json history: \(full)")
        expect(full.count == 5 && full[3]["exitCode"] as? Int == 1 && full[3]["summary"] as? String == "disk full" &&
               full[3]["log"] as? String == f.failedLog && full[2]["skippedCount"] as? Int == 2, "full json history: \(full)")
        expect(full[2]["trigger"] as? String == "catchUp" && full[2]["triggerLabel"] as? String == "catch-up" && full[1]["phase"] == nil,
               "json keeps the stable trigger value and adds the display label: \(full[2])")
    }

    private func checkLog(_ f: HistoryFixture) {
        let latest = f.cli("--log", "backup")
        expect(latest.code == 0 && latest.output == "# header ddd444\ncurrent line 1\ncurrent line 2\ncurrent line 3",
               "default log is the latest run with one: \(latest)")
        let tail = f.cli("--log", "backup", "--run", "3")
        expect(tail.code == 0 && tail.output.components(separatedBy: "\n").count == 50 &&
               tail.output.hasPrefix("failed line 71\n") && tail.output.hasSuffix("failed line 120"), "default tail is 50 lines")
        let short = f.cli("--log", "backup", "--run", "bbb222", "--tail", "2")
        expect(short.output == "failed line 119\nfailed line 120", "--run accepts a run id and --tail a count: \(short)")
        let whole = f.cli("--log", "backup", "--tail", "0", "--run", "4")
        expect(whole.code == 0 && whole.output.components(separatedBy: "\n").count == 6 && whole.output.hasPrefix("# header aaa111"),
               "--tail 0 prints the whole log: \(whole)")
    }

    private func checkFailures(_ f: HistoryFixture) {
        let failures: [([String], Int32, String)] = [
            (["--history", "missing"], 1, "Error: No task with id missing."),
            (["--log", "missing"], 1, "Error: No task with id missing."),
            (["--history", "fresh"], 1, "Error: Task “Fresh” (fresh) has no runs yet."),
            (["--log", "fresh"], 1, "Error: Task “Fresh” (fresh) has no runs yet."),
            (["--log", "backup", "--run", "1"], 1, "Error: Log not found (it may have been removed with older runs): "),
            (["--log", "backup", "--run", "2"], 1, "Error: Run ccc333 (Skipped ×2) has no log."),
            (["--log", "backup", "--run", "9"], 1, "Error: No run with index 9 for task backup; see --history backup."),
            (["--log", "backup", "--run", "nope"], 1, "Error: No run nope for task backup; see --history backup."),
            (["--history"], 2, "--history needs a task id. See --tasks-help."),
            (["--log", "--tail", "3"], 2, "--log needs a task id. See --tasks-help."),
            (["--history", "backup", "--limit", "0"], 2, "--limit needs a number of at least 1."),
            (["--history", "backup", "--limit"], 2, "--limit needs a whole number."),
            (["--log", "backup", "--tail", "-1"], 2, "--tail needs a whole number."),
            (["--log", "backup", "--json"], 2, "Unknown option --json for --log."),
            (["--history", "backup", "extra"], 2, "Unknown option extra for --history."),
        ]
        for (arguments, code, message) in failures {
            let result = TaskCLI.run(["ProcessesMenu"] + arguments, environment: TaskCLI.Environment(store: f.store))
            expect(result.code == code && result.output.hasPrefix(message), "\(arguments): \(result)")
        }
    }

    /// --history lists runs newest first as text and JSON.
    @Test func historyListsRunsNewestFirst() throws {
        try checkHistory(HistoryFixture())
    }

    /// --log prints the selected run's log tail.
    /// TASK-R8-4: index 0 is labelled by phase (waiting for network, starting, running); triggers use the app's labels.
    @Test func claimPhaseAndTriggerLabels() throws {
        let f = try HistoryFixture()
        var network = f.backup
        network.needsNetwork = true
        func first(_ task: TaskDefinition, _ current: CurrentRun) throws -> (String, [String: Any], String) {
            try f.store.save(TaskConfig(tasks: [task, f.fresh]))
            var runtime = TaskRuntimeState(for: task, fallbackAnchor: f.base)
            runtime.append(RunRecord(id: "r1", trigger: .retry, startedAt: f.base, duration: 1, status: .failed, exitCode: 1,
                                     retry: RetryAttempt(number: 1, total: 3)))
            runtime.current = current
            try f.store.save(TaskStateFile(tasks: [task.id: runtime]))
            let text = f.cli("--history", "backup").output
            let json = try #require(try JSONSerialization.jsonObject(with: Data(f.cli("--history", "backup", "--json").output.utf8)) as? [[String: Any]])
            return (text.components(separatedBy: "\n")[1], json[0], text)
        }
        let claimedAt = f.base.addingTimeInterval(600)
        let waiting = try first(network, CurrentRun(runID: "c1", trigger: .retry, claimedAt: claimedAt, retry: RetryAttempt(number: 2, total: 3)))
        expect(waiting.0.hasPrefix("0. Waiting for network · ") && waiting.0.contains("· retry 2/3 · run c1")
               && waiting.1["phase"] as? String == "waitingForNetwork" && waiting.1["triggerLabel"] as? String == "retry 2/3",
               "a claim without a process of a network task waits for the network: \(waiting)")
        let starting = try first(network, CurrentRun(runID: "c2", trigger: .catchUp, claimedAt: claimedAt, pid: 4242,
                                                     pidStartSeconds: 1, pidStartMicroseconds: 1))
        expect(starting.0.hasPrefix("0. Starting · ") && starting.0.contains("· catch-up · run c2") && starting.1["phase"] as? String == "starting",
               "a durable PID not yet resumed is starting: \(starting)")
        let running = try first(network, CurrentRun(runID: "c3", trigger: .manual, claimedAt: claimedAt, startedAt: claimedAt))
        expect(running.0.hasPrefix("0. Running · ") && running.0.contains("· manual · run c3") && running.1["phase"] as? String == "running",
               "a started run is running: \(running)")
        let preparing = try first(f.backup, CurrentRun(runID: "c4", trigger: .scheduled, claimedAt: claimedAt))
        expect(preparing.0.hasPrefix("0. Starting · ") && preparing.0.contains("· scheduled · run c4"),
               "a claim of a task that needs no network is being prepared: \(preparing)")
        expect(preparing.2.contains("1. Failed: exit 1 · ") && preparing.2.contains("· retry 1/3 · run r1"), "retry records show retry n/N: \(preparing.2)")
    }

    @Test func logPrintsSelectedRunTail() throws {
        checkLog(try HistoryFixture())
    }

    /// Unknown ids, tasks without runs, missing logs and bad options fail with clear messages.
    @Test func errorsFailWithClearMessages() throws {
        checkFailures(try HistoryFixture())
    }

    /// --history and --log only read, even while the config lock is held.
    @Test func readCommandsOnlyReadUnderConfigLock() throws {
        let f = try HistoryFixture()
        // Hold the edit lock as a concurrent writer would: read commands must not wait for it.
        let lockFD = f.holdConfigLock()
        defer { f.releaseConfigLock(lockFD) }
        let lockedBefore = f.files()
        let clock = ContinuousClock()
        let start = clock.now
        try checkHistory(f)
        checkLog(f)
        checkFailures(f)
        expect(clock.now - start < .seconds(5), "read commands do not wait for the config lock")
        expect(f.same(f.files(), lockedBefore), "read commands create and change no file")
    }

    /// Damaged config and logs over the cap are handled read-only.
    @Test func damagedConfigAndCappedLogs() throws {
        let f = try HistoryFixture()
        let store = f.store
        // Damaged files are reported without backups; a huge log is read only up to the cap.
        let goodConfig = try Data(contentsOf: store.configURL)
        try store.write(Data("{damaged".utf8), to: store.configURL)
        let damaged = f.files()
        expect(f.cli("--history", "backup").code == 1 && f.cli("--log", "backup").code == 1 && f.same(f.files(), damaged),
               "damaged tasks.json fails without a backup copy")
        try store.write(goodConfig, to: store.configURL)

        let big = store.runLogURL(taskID: f.backup.id, creationID: f.backup.creationID, runID: "big", startedAt: f.base)
        let line = String(repeating: "x", count: 99) + "\n"
        try store.write(Data(String(repeating: line, count: 60_000).utf8), to: big)
        var state = try store.loadState().file
        try #require(state.tasks[f.backup.id] != nil)
        state.tasks[f.backup.id]!.append(RunRecord(id: "big", trigger: .manual, startedAt: f.base.addingTimeInterval(20_000), duration: 1,
                                                   status: .succeeded, logPath: big.path))
        try store.save(state)
        let capped = f.cli("--log", "backup", "--run", "big", "--tail", "0")
        expect(capped.code == 0 && capped.output.hasPrefix("# (showing the last 5 MB of ") &&
               capped.output.utf8.count <= TaskCLI.maxLogReadBytes + 200, "a log over the cap prints only its last 5 MB")
        expect(f.cli("--log", "backup", "--run", "big", "--tail", "1").output == String(line.dropLast()), "a capped log still tails")
    }
}

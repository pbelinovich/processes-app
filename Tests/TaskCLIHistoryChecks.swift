import Foundation
import Darwin

// `--history` and `--log`: output, run selection, error cases, and that they only read
// (no file is created or changed, and a held config lock does not block them). Nothing is launched.

func expect(_ condition: Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
    if !condition { fatalError("FAIL: \(message)", file: file, line: line) }
}

@main
enum TaskCLIHistoryChecks {
    static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("processes-history-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TaskStore(directory: directory)
        try store.prepareDirectory(directory)

        let backup = TaskDefinition(id: "backup", name: "Backup photos", executable: "/usr/bin/false", workingDirectory: "/tmp",
                                    schedule: .interval(minutes: 60), creationID: UUID())
        let fresh = TaskDefinition(id: "fresh", name: "Fresh", executable: "/usr/bin/true", workingDirectory: "/tmp",
                                   schedule: .daily(hour: 3, minute: 0), creationID: UUID())
        try store.save(TaskConfig(tasks: [backup, fresh]))

        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let logs = store.logDirectory(backup.id, creationID: backup.creationID)
        try store.prepareDirectory(store.logsURL)
        try store.prepareDirectory(logs)
        func writeLog(_ runID: String, lines: Int, prefix: String) throws -> String {
            let url = store.runLogURL(taskID: backup.id, creationID: backup.creationID, runID: runID, startedAt: base)
            let text = "# header \(runID)\n" + (1...lines).map { "\(prefix) line \($0)" }.joined(separator: "\n") + "\n"
            try store.write(Data(text.utf8), to: url)
            return url.path
        }
        let firstLog = try writeLog("aaa111", lines: 5, prefix: "first")
        let failedLog = try writeLog("bbb222", lines: 120, prefix: "failed")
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

        // Hold the edit lock as a concurrent writer would: read commands must not wait for it.
        let lockFD = open(directory.appendingPathComponent(".tasks.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        expect(lockFD >= 0 && flock(lockFD, LOCK_EX) == 0, "test holds the config lock")
        let lockedBefore = files()
        let clock = ContinuousClock()
        let start = clock.now

        let text = cli("--history", "backup")
        expect(text.code == 0, "history succeeds: \(text)")
        let lines = text.output.components(separatedBy: "\n")
        expect(lines[0] == "Backup photos (backup): 5 runs, newest first", "history heading: \(lines[0])")
        expect(lines[1].hasPrefix("0. Running · ") && lines[1].hasSuffix("· scheduled · run ddd444"), "run in progress first: \(lines[1])")
        expect(lines[3].hasPrefix("1. Failed: signal 9 · "), "newest finished run is index 1: \(lines[3])")
        expect(text.output.contains("2. Skipped ×2 · ") && text.output.contains("catchUp · run ccc333"), "skips keep their count and trigger")
        expect(text.output.contains("3. Failed: exit 1 · ") && text.output.contains("· 1 min 15 s · manual · run bbb222\n   disk full\n   log: \(failedLog)"),
               "failed run shows duration, trigger, summary and log: \(text.output)")
        expect(lines.last?.hasPrefix("   log: \(firstLog)") == true, "oldest run last")

        let limited = cli("--history", "backup", "--limit", "2", "--json")
        expect(limited.code == 0, "json history succeeds: \(limited)")
        let runs = try JSONSerialization.jsonObject(with: Data(limited.output.utf8)) as! [[String: Any]]
        expect(runs.count == 2 && runs[0]["status"] as? String == "running" && runs[0]["index"] as? Int == 0, "limit counts the run in progress")
        expect(runs[1]["status"] as? String == "failed" && runs[1]["signal"] as? Int == 9 && runs[1]["result"] as? String == "Failed: signal 9" &&
               runs[1]["durationSeconds"] as? Int == 1 && runs[1]["trigger"] as? String == "scheduled", "json fields: \(runs[1])")
        expect(cli("--json", "--history", "backup").code == 2, "the command comes first")
        let full = try JSONSerialization.jsonObject(with: Data(cli("--history", "backup", "--json").output.utf8)) as! [[String: Any]]
        expect(full.count == 5 && full[3]["exitCode"] as? Int == 1 && full[3]["summary"] as? String == "disk full" &&
               full[3]["log"] as? String == failedLog && full[2]["skippedCount"] as? Int == 2, "full json history: \(full)")
        print("PASS: --history lists runs newest first as text and JSON")

        let latest = cli("--log", "backup")
        expect(latest.code == 0 && latest.output == "# header ddd444\ncurrent line 1\ncurrent line 2\ncurrent line 3",
               "default log is the latest run with one: \(latest)")
        let tail = cli("--log", "backup", "--run", "3")
        expect(tail.code == 0 && tail.output.components(separatedBy: "\n").count == 50 &&
               tail.output.hasPrefix("failed line 71\n") && tail.output.hasSuffix("failed line 120"), "default tail is 50 lines")
        let short = cli("--log", "backup", "--run", "bbb222", "--tail", "2")
        expect(short.output == "failed line 119\nfailed line 120", "--run accepts a run id and --tail a count: \(short)")
        let whole = cli("--log", "backup", "--tail", "0", "--run", "4")
        expect(whole.code == 0 && whole.output.components(separatedBy: "\n").count == 6 && whole.output.hasPrefix("# header aaa111"),
               "--tail 0 prints the whole log: \(whole)")
        print("PASS: --log prints the selected run's log tail")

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
            let result = TaskCLI.run(["ProcessesMenu"] + arguments, environment: TaskCLI.Environment(store: store))
            expect(result.code == code && result.output.hasPrefix(message), "\(arguments): \(result)")
        }
        print("PASS: unknown ids, tasks without runs, missing logs and bad options fail with clear messages")

        expect(clock.now - start < .seconds(5), "read commands do not wait for the config lock")
        expect(same(files(), lockedBefore), "read commands create and change no file")
        flock(lockFD, LOCK_UN)
        close(lockFD)
        print("PASS: --history and --log only read, even while the config lock is held")

        // Damaged files are reported without backups; a huge log is read only up to the cap.
        let goodConfig = try Data(contentsOf: store.configURL)
        try store.write(Data("{damaged".utf8), to: store.configURL)
        let damaged = files()
        expect(cli("--history", "backup").code == 1 && cli("--log", "backup").code == 1 && same(files(), damaged),
               "damaged tasks.json fails without a backup copy")
        try store.write(goodConfig, to: store.configURL)

        let big = store.runLogURL(taskID: backup.id, creationID: backup.creationID, runID: "big", startedAt: base)
        let line = String(repeating: "x", count: 99) + "\n"
        try store.write(Data(String(repeating: line, count: 60_000).utf8), to: big)
        var state = try store.loadState().file
        state.tasks[backup.id]!.append(RunRecord(id: "big", trigger: .manual, startedAt: base.addingTimeInterval(20_000), duration: 1,
                                                 status: .succeeded, logPath: big.path))
        try store.save(state)
        let capped = cli("--log", "backup", "--run", "big", "--tail", "0")
        expect(capped.code == 0 && capped.output.hasPrefix("# (showing the last 5 MB of ") &&
               capped.output.utf8.count <= TaskCLI.maxLogReadBytes + 200, "a log over the cap prints only its last 5 MB")
        expect(cli("--log", "backup", "--run", "big", "--tail", "1").output == String(line.dropLast()), "a capped log still tails")
        print("PASS: damaged config and logs over the cap are handled read-only")
    }
}

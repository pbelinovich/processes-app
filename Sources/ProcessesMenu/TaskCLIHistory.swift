import Foundation
import Darwin

/// Read-only CLI views of a task's runs: `--history <id> [--limit N] [--json]` and
/// `--log <id> [--run <run id or index>] [--tail N]`. They read tasks.json and state.json like
/// `--list-tasks` (no lock, no backup copies, no other files) and open logs read-only.
extension TaskCLI {
    static let readCommands: Set<String> = ["--history", "--log"]

    /// Logs are written with this cap; reading never returns more than its last bytes.
    static let maxLogReadBytes = LaunchRequest.defaultMaxLogBytes
    static let defaultLogTail = 50

    /// One row of `--history`: index 1 is the newest finished run, index 0 the run in progress.
    struct HistoryEntry {
        var index: Int
        var runID: String
        var status: String
        var result: String
        var startedAt: Date
        var duration: TimeInterval?
        var exitCode: Int32?
        var signal: Int32?
        var trigger: RunTrigger
        var summary: String?
        var logPath: String?
        var skippedCount: Int?
        var retry: RetryAttempt? = nil
        /// For index 0: waitingForNetwork, starting or running.
        var phase: String? = nil
    }

    static func runReadCommand(_ command: String, _ options: [String], environment: Environment) -> Result {
        do {
            guard let id = options.first, !id.hasPrefix("--") else { throw OptionError("\(command) needs a task id.") }
            var flags = options.dropFirst()
            func value(_ flag: String) throws -> Int {
                guard let text = flags.popFirst(), let number = Int(text), number >= 0 else {
                    throw OptionError("\(flag) needs a whole number.")
                }
                return number
            }
            if command == "--history" {
                var limit: Int?
                var asJSON = false
                while let flag = flags.popFirst() {
                    switch flag {
                    case "--json": asJSON = true
                    case "--limit":
                        let number = try value(flag)
                        guard number > 0 else { throw OptionError("--limit needs a number of at least 1.") }
                        limit = number
                    default: throw OptionError("Unknown option \(flag) for \(command).")
                    }
                }
                return try history(id, limit: limit, json: asJSON, environment: environment)
            } else {
                var run: String?
                var tail = defaultLogTail
                while let flag = flags.popFirst() {
                    switch flag {
                    case "--run":
                        guard let text = flags.popFirst(), !text.isEmpty else { throw OptionError("--run needs a run id or index.") }
                        run = text
                    case "--tail": tail = try value(flag)
                    default: throw OptionError("Unknown option \(flag) for \(command).")
                    }
                }
                return try log(id, run: run, tail: tail, environment: environment)
            }
        } catch let error as OptionError {
            return Result(output: error.message + " See --tasks-help.", code: 2)
        } catch {
            return Result(output: "Error: " + ((error as? LocalizedError)?.errorDescription ?? error.localizedDescription), code: 1)
        }
    }

    private struct OptionError: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    /// The task with this id and its runs, newest first (a run in progress comes first, as index 0).
    static func historyEntries(_ id: String, environment: Environment) throws -> (TaskDefinition, [HistoryEntry]) {
        let config: TaskConfig
        switch environment.store.loadConfig(readOnly: true) {
        case .missing: throw Failure.usage("No task with id \(id).")
        case .broken(let message, _): throw Failure.usage(message)
        case .loaded(let loaded): config = loaded
        }
        guard let task = config.tasks.first(where: { $0.id == id }) else { throw Failure.usage("No task with id \(id).") }
        let snapshot = try environment.store.loadState(readOnly: true)
        guard let state = snapshot.file.tasks[id], state.creationID == task.creationID else { return (task, []) }
        var entries: [HistoryEntry] = []
        if let current = state.current {
            entries.append(HistoryEntry(index: 0, runID: current.runID, status: "running", result: claimPhase(current, task: task).label,
                                        startedAt: current.startedAt ?? current.claimedAt, trigger: current.trigger,
                                        logPath: current.logPath, retry: current.retry, phase: claimPhase(current, task: task).key))
        }
        for (offset, record) in state.history.reversed().enumerated() {
            entries.append(HistoryEntry(index: offset + 1, runID: record.id, status: record.status.rawValue, result: record.resultLabel,
                                        startedAt: record.startedAt, duration: record.duration, exitCode: record.exitCode,
                                        signal: record.signal, trigger: record.trigger, summary: record.summary,
                                        logPath: record.logPath, skippedCount: record.skippedCount, retry: record.retry))
        }
        return (task, entries)
    }

    /// Where a claim is, from what state.json records: a run has started once its PID is resumed (`startedAt`);
    /// a durable PID before that is a start in progress; without one, a task that needs the network is waiting
    /// for it (preparation then takes moments), any other task is being prepared.
    static func claimPhase(_ current: CurrentRun, task: TaskDefinition) -> (key: String, label: String) {
        if current.startedAt != nil { return ("running", "Running") }
        if current.pid == nil && task.needsNetwork { return ("waitingForNetwork", "Waiting for network") }
        return ("starting", "Starting")
    }

    static func history(_ id: String, limit: Int?, json asJSON: Bool, environment: Environment) throws -> Result {
        let (task, all) = try historyEntries(id, environment: environment)
        guard !all.isEmpty else { throw Failure.usage("Task “\(task.name)” (\(id)) has no runs yet.") }
        let entries = limit.map { Array(all.prefix($0)) } ?? all
        if asJSON {
            return Result(output: try json(entries.map { entry -> [String: Any] in
                var run: [String: Any] = ["index": entry.index, "runID": entry.runID, "status": entry.status, "result": entry.result,
                                          "startedAt": localISO.string(from: entry.startedAt), "trigger": entry.trigger.rawValue,
                                          "triggerLabel": entry.trigger.label(retry: entry.retry)]
                if entry.index == 0 { run["phase"] = entry.phase }
                if let duration = entry.duration { run["durationSeconds"] = RunRecord.displaySeconds(duration) ?? 0 }
                if let code = entry.exitCode { run["exitCode"] = Int(code) }
                if let signal = entry.signal { run["signal"] = Int(signal) }
                if let summary = entry.summary { run["summary"] = summary }
                if let log = entry.logPath { run["log"] = log }
                if let count = entry.skippedCount { run["skippedCount"] = count }
                if let retry = entry.retry { run["retry"] = retry.label }
                return run
            }), code: 0)
        }
        var lines = ["\(task.name) (\(task.id)): \(all.count) run\(all.count == 1 ? "" : "s"), newest first"]
        for entry in entries {
            var fields = [entry.result, localISO.string(from: entry.startedAt)]
            if let duration = entry.duration, entry.status != RunStatus.skipped.rawValue {
                fields.append(RunRecord.displaySeconds(duration).map { durationText($0) } ?? "?")
            }
            fields.append(entry.trigger.label(retry: entry.retry))
            fields.append("run \(entry.runID)")
            lines.append("\(entry.index). " + fields.joined(separator: " · "))
            if let summary = entry.summary {
                lines.append("   " + summary.replacingOccurrences(of: "\n", with: "\n   "))
            }
            if let log = entry.logPath { lines.append("   log: " + log) }
        }
        if entries.count < all.count { lines.append("(\(all.count - entries.count) older not shown)") }
        return Result(output: lines.joined(separator: "\n"), code: 0)
    }

    static func durationText(_ seconds: Int) -> String {
        if seconds < 60 { return "\(seconds) s" }
        if seconds < 3600 { return "\(seconds / 60) min \(seconds % 60) s" }
        return "\(seconds / 3600) h \(seconds % 3600 / 60) min"
    }

    /// Prints a run's log: by default the latest run that has one, its last `tail` lines (0 = all, within the log cap).
    static func log(_ id: String, run: String?, tail: Int, environment: Environment) throws -> Result {
        let (task, entries) = try historyEntries(id, environment: environment)
        guard !entries.isEmpty else { throw Failure.usage("Task “\(task.name)” (\(id)) has no runs yet.") }
        let entry: HistoryEntry
        if let run {
            if let index = Int(run) {
                guard let match = entries.first(where: { $0.index == index }) else {
                    throw Failure.usage("No run with index \(index) for task \(id); see --history \(id).")
                }
                entry = match
            } else {
                guard let match = entries.first(where: { $0.runID == run }) else {
                    throw Failure.usage("No run \(run) for task \(id); see --history \(id).")
                }
                entry = match
            }
        } else {
            guard let latest = entries.first(where: { $0.logPath != nil }) else {
                throw Failure.usage("No run of task \(id) has a log.")
            }
            entry = latest
        }
        guard let path = entry.logPath else {
            throw Failure.usage("Run \(entry.runID) (\(entry.result)) has no log.")
        }
        let text = try readLog(at: path, tail: tail)
        return Result(output: text, code: 0)
    }

    /// Reads at most the last `maxLogReadBytes` of a regular file without following a final symlink.
    static func readLog(at path: String, tail: Int) throws -> String {
        guard !path.containsNUL else { throw Failure.usage("Log not found: \(path)") }
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else {
            let failure = errno
            if failure == ENOENT { throw Failure.usage("Log not found (it may have been removed with older runs): \(path)") }
            throw Failure.usage("Could not open log \(path): \(String(cString: strerror(failure)))")
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw Failure.usage("Not a log file: \(path)") }
        let truncated = info.st_size > off_t(maxLogReadBytes)
        let data: Data
        do {
            if truncated { try handle.seek(toOffset: UInt64(info.st_size - off_t(maxLogReadBytes))) }
            data = try handle.read(upToCount: maxLogReadBytes) ?? Data()
        } catch {
            throw Failure.usage("Could not read log \(path): \(error.localizedDescription)")
        }
        var lines = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
        if lines.last == "" { lines.removeLast() }
        // A partial first line after seeking is not shown.
        if truncated, !lines.isEmpty { lines.removeFirst() }
        var shown = tail == 0 ? lines[...] : lines.suffix(tail)
        var note: [Substring] = []
        if truncated && shown.startIndex == lines.startIndex {
            note = ["# (showing the last \(maxLogReadBytes / 1_048_576) MB of \(path))"]
        }
        if shown.isEmpty { shown = ["(log is empty)"] }
        return (note + shown).joined(separator: "\n")
    }
}

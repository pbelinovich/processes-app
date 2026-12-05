import Foundation
import Darwin

/// Command-line access to background tasks for people and coding agents:
/// `/Applications/Processes.app/Contents/MacOS/ProcessesMenu --tasks-help`.
/// Edits go through the same locked read-modify-write as the app; the scheduler picks up changes asynchronously.
enum TaskCLI {
    static let changedNotification = "local.processes.tasks.changed"
    static let runNotification = "local.processes.tasks.run"
    struct RunRequest: Equatable, Sendable {
        private static let taskKey = "taskID"
        private static let generationKey = "creationID"
        private static let legacyGeneration = "legacy"

        let id: String
        let creationID: UUID?

        init(task: TaskDefinition) {
            id = task.id
            creationID = task.creationID
        }

        static func taskID(in userInfo: [AnyHashable: Any]?) -> String? {
            guard let id = userInfo?[taskKey] as? String, !id.isEmpty, !id.containsNUL else { return nil }
            return id
        }

        /// An explicit legacy marker is distinct from a missing or malformed generation.
        init?(userInfo: [AnyHashable: Any]?) {
            guard let id = Self.taskID(in: userInfo),
                  let generation = userInfo?[Self.generationKey] as? String else { return nil }
            self.id = id
            if generation == Self.legacyGeneration {
                creationID = nil
            } else {
                guard let uuid = UUID(uuidString: generation) else { return nil }
                creationID = uuid
            }
        }

        var userInfo: [String: String] {
            [Self.taskKey: id, Self.generationKey: creationID?.uuidString ?? Self.legacyGeneration]
        }
    }

    static let commands: Set<String> = ["--tasks-help", "--list-tasks", "--add-task", "--update-task", "--remove-task",
                                        "--enable-task", "--disable-task", "--run-task", "--history", "--log"]

    struct Environment {
        var store: TaskStore
        var now: () -> Date = Date.init
        var calendar: Calendar = .current
        var readInput: (String) throws -> Data = { argument in
            if argument == "-" { return try FileHandle.standardInput.readToEnd() ?? Data() }
            return try Data(contentsOf: URL(fileURLWithPath: argument))
        }
        var validate: (TaskDefinition) -> [String] = { $0.validationErrors }
        var isAppRunning: () -> Bool = { false }
        var currentDirectory: () -> String = { FileManager.default.currentDirectoryPath }
        /// Distributed notification (name, support directory, user info) to the running app.
        var post: (String, String, [String: String]?) -> Void = { _, _, _ in }

        func notify(_ name: String, request: RunRequest? = nil) {
            post(name, store.notificationScope, request?.userInfo)
        }
    }

    struct Result: Equatable {
        var output: String
        var code: Int32
    }

    static func isInvocation(_ arguments: [String]) -> Bool {
        let options = arguments.dropFirst()
        return options.elementsEqual(["--enable-login-item"]) == false && options.contains { $0.hasPrefix("--") }
    }

    static func run(_ arguments: [String], environment: Environment) -> Result {
        let options = arguments.dropFirst()
        guard let command = options.first, commands.contains(command) else {
            return Result(output: "Unknown task option. See --tasks-help.\n\n" + guide, code: 2)
        }
        if readCommands.contains(command) { return runReadCommand(command, Array(options.dropFirst()), environment: environment) }
        if command == "--add-task", TaskCLIQuickAdd.isFlagForm(Array(options.dropFirst())) {
            return quickAdd(Array(options.dropFirst()), environment: environment)
        }
        let needsValue = command != "--tasks-help" && command != "--list-tasks"
        guard options.count <= (needsValue ? 2 : 1) else {
            return Result(output: "Unexpected arguments for \(command). See --tasks-help.", code: 2)
        }
        let value = options.dropFirst().first
        let store = environment.store
        do {
            switch command {
            case "--tasks-help":
                return Result(output: guide, code: 0)
            case "--list-tasks":
                return Result(output: try list(environment), code: 0)
            case "--add-task", "--update-task":
                guard let value else { throw Failure.usage("\(command) needs a JSON file path or - for stdin.") }
                let input = try environment.readInput(value)
                let saved = try saveDefinition(input, updating: command == "--update-task", environment: environment)
                environment.notify(changedNotification)
                return Result(output: try json(savedSummary(saved, environment: environment)) + appliesNote(environment), code: 0)
            case "--remove-task", "--enable-task", "--disable-task":
                guard let id = value else { throw Failure.usage("\(command) needs a task id.") }
                let removeOffline = command == "--remove-task" && !environment.isAppRunning()
                var removed: TaskDefinition?
                var otherIDs: Set<String> = []
                _ = try store.modify(now: environment.now) { config in
                    guard let index = config.tasks.firstIndex(where: { $0.id == id }) else { throw Failure.usage("No task with id \(id).") }
                    if command == "--remove-task" {
                        if removeOffline { otherIDs = Set(config.tasks.map(\.id)) }
                        removed = config.tasks.remove(at: index)
                    } else {
                        config.tasks[index].enabled = command == "--enable-task"
                    }
                }
                // Cleanup uses the generation removed under the lock, even after an immediate re-add.
                if removeOffline, let removed {
                    if let snapshot = try? store.loadState(), snapshot.warning == nil {
                        var runtime = snapshot.file
                        if removed.creationID == nil {
                            store.migrateLogs(for: [id], otherIDs: otherIDs, state: &runtime)
                        } else {
                            store.migrateGenerationLogs(for: removed, state: &runtime)
                        }
                    }
                    store.removeLogs(removed.id, creationID: removed.creationID)
                }
                environment.notify(changedNotification)
                return Result(output: "OK" + appliesNote(environment), code: 0)
            case "--run-task":
                guard let id = value else { throw Failure.usage("--run-task needs a task id.") }
                guard case .loaded(let config) = store.loadConfig(readOnly: true),
                      let task = config.tasks.first(where: { $0.id == id }) else {
                    throw Failure.usage("No task with id \(id).")
                }
                let problems = task.configurationProblems
                guard problems.isEmpty else { throw Failure.usage("Task cannot run until it is fixed:\n- " + problems.joined(separator: "\n- ")) }
                guard environment.isAppRunning() else { throw Failure.usage("Processes is not running; open it first.") }
                environment.notify(runNotification, request: RunRequest(task: task))
                return Result(output: "Requested. Check the result with --list-tasks.", code: 0)
            default:
                return Result(output: guide, code: 2)
            }
        } catch {
            return Result(output: "Error: " + ((error as? LocalizedError)?.errorDescription ?? error.localizedDescription), code: 1)
        }
    }

    /// `--add-task` with flags: one command adds the task, prints argv, folder and nextRun, and can run it.
    private static func quickAdd(_ options: [String], environment: Environment) -> Result {
        do {
            let parsed = try TaskCLIQuickAdd.parse(options, currentDirectory: environment.currentDirectory())
            let input = try JSONSerialization.data(withJSONObject: parsed.object)
            if parsed.dryRun {
                let task = try decode(input, existing: nil)
                let errors = environment.validate(task)
                guard errors.isEmpty else { throw Failure.invalid(errors) }
                var result = summary(task, environment: environment)
                let state = TaskRuntimeState(for: task, fallbackAnchor: environment.now(), useRevisionDate: false)
                if let next = ScheduleRules.nextRun(task, state: state, now: environment.now(), calendar: environment.calendar) {
                    result["nextRun"] = localISO.string(from: next)
                }
                return Result(output: try json(result) + "\nDry run: nothing saved.", code: 0)
            }
            let saved = storedCopy(of: try saveDefinition(input, updating: false, environment: environment), environment: environment)
            environment.notify(changedNotification)
            var note = appliesNote(environment)
            if parsed.run {
                if environment.isAppRunning() {
                    environment.notify(runNotification, request: RunRequest(task: saved))
                    note += "\nRun requested. Check it with --history \(saved.id)."
                } else {
                    note += "\nNot run: Processes is not running; open it, then use --run-task \(saved.id)."
                }
            }
            return Result(output: try json(savedSummary(saved, environment: environment)) + note, code: 0)
        } catch {
            return Result(output: "Error: " + ((error as? LocalizedError)?.errorDescription ?? error.localizedDescription), code: 1)
        }
    }

    /// The saved task with nextRun, so callers need no separate --list-tasks.
    private static func savedSummary(_ task: TaskDefinition, environment: Environment) -> [String: Any] {
        let stored = storedCopy(of: task, environment: environment)
        let snapshot = try? environment.store.loadState(readOnly: true)
        return summary(stored, environment: environment, snapshot: snapshot, schedulerOnline: environment.isAppRunning())
    }

    /// The store stamps the generation and schedule revision while saving; use the stored copy.
    private static func storedCopy(of task: TaskDefinition, environment: Environment) -> TaskDefinition {
        if case .loaded(let config) = environment.store.loadConfig(readOnly: true),
           let match = config.tasks.first(where: { $0.id == task.id }) {
            return match
        }
        return task
    }

    private static func saveDefinition(_ input: Data, updating: Bool, environment: Environment) throws -> TaskDefinition {
        let store = environment.store
        func validate(_ task: TaskDefinition) throws {
            let errors = environment.validate(task)
            guard errors.isEmpty else { throw Failure.invalid(errors) }
        }
        if !updating {
            let task = try decode(input, existing: nil)
            try validate(task)
            _ = try store.modify(now: environment.now) { config in
                guard !config.tasks.contains(where: { $0.id == task.id }) else {
                    throw Failure.usage("A task with id \(task.id) already exists; use --update-task.")
                }
                config.tasks.append(task)
            }
            return task
        }

        // A folder check may block. Validate against a snapshot, then verify it is still current
        // under the edit lock. A concurrent edit is merged and validated again outside the lock.
        var original: TaskDefinition?
        for _ in 0..<5 {
            let tasks: [TaskDefinition]
            switch store.loadConfig() {
            case .loaded(let config): tasks = config.tasks
            case .missing: tasks = []
            case .broken(let message, _): throw TaskStore.Failure.damaged(message)
            }
            let task = try decode(input, existing: tasks)
            guard let previous = tasks.first(where: { $0.id == task.id }) else {
                throw Failure.usage("No task with id \(task.id).")
            }
            if let original {
                guard previous.creationID == original.creationID else { throw Failure.staleTask }
            } else {
                original = previous
            }
            try validate(task)
            do {
                _ = try store.modify(now: environment.now) { config in
                    guard let index = config.tasks.firstIndex(where: { $0.id == task.id }) else {
                        throw Failure.usage("No task with id \(task.id).")
                    }
                    guard config.tasks[index].creationID == previous.creationID else { throw Failure.staleTask }
                    guard config.tasks[index] == previous else { throw Failure.concurrentEdit }
                    config.tasks[index] = task
                }
                return task
            } catch Failure.concurrentEdit {
                continue
            }
        }
        throw Failure.concurrentEdit
    }

    /// Accepts a partial object; for updates the given keys overlay the existing task with that id.
    static func decode(_ data: Data, existing: [TaskDefinition]?) throws -> TaskDefinition {
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure.usage("Input must be one JSON object.")
        }
        if let existing {
            guard let id = object["id"] as? String, let current = existing.first(where: { $0.id == id }) else {
                throw Failure.usage("--update-task needs the \"id\" of an existing task.")
            }
            let base = try JSONSerialization.jsonObject(with: TaskStore.encoder.encode(current)) as! [String: Any]
            object = base.merging(object) { _, new in new }
        }
        do {
            return try TaskStore.decoder.decode(TaskDefinition.self, from: JSONSerialization.data(withJSONObject: object))
        } catch {
            throw Failure.usage("Invalid task: \(TaskStore.describe(error)). See --tasks-help.")
        }
    }

    /// Read-only: never creates directories, backups or any other file.
    static func list(_ environment: Environment,
                     loadState: (TaskStore) throws -> TaskStore.LoadedState = { try $0.loadState(readOnly: true) }) throws -> String {
        switch environment.store.loadConfig(readOnly: true) {
        case .missing: return "[]"
        case .broken(let message, _): throw Failure.usage(message)
        case .loaded(let config):
            guard !config.tasks.isEmpty else { return "[]" }
            let snapshot = try loadState(environment.store)
            let schedulerOnline = environment.isAppRunning()
            return try json(config.tasks.map { summary($0, environment: environment, snapshot: snapshot, schedulerOnline: schedulerOnline) })
        }
    }

    private static func summary(_ task: TaskDefinition, environment: Environment, snapshot: TaskStore.LoadedState? = nil,
                                schedulerOnline: Bool = false) -> [String: Any] {
        var result: [String: Any] = ["id": task.id, "name": task.name, "enabled": task.enabled, "schedule": task.schedule.summary,
                                     "argv": task.argv(), "workingDirectory": task.expandedWorkingDirectory]
        let problems = task.configurationProblems
        if !problems.isEmpty { result["problems"] = problems }
        if let retry = task.retry { result["retry"] = ["count": retry.count, "delayMinutes": retry.delayMinutes] }
        result["needsNetwork"] = task.needsNetwork
        result["keepAwake"] = task.keepAwake
        result["onlyOnACPower"] = task.onlyOnACPower
        // References only: the values stay in the Keychain.
        if !task.keychainEnvironment.isEmpty {
            result["keychainEnvironment"] = task.keychainEnvironment.mapValues { ["service": $0.service, "account": $0.account] }
        }
        guard let snapshot else { return result }
        var state = snapshot.file.tasks[task.id]
        if state?.creationID != task.creationID { state = nil }
        if !snapshot.recovery.needsSafeAnchor(task.id) {
            if state == nil, let revision = task.scheduleRevision {
                state = TaskRuntimeState(for: task, fallbackAnchor: revision.effectiveAt)
            } else {
                state?.applyScheduleRevision(of: task)
            }
        }
        if let state, let next = ScheduleRules.nextRun(task, state: state, now: environment.now(), calendar: environment.calendar) {
            result["nextRun"] = localISO.string(from: next)
        }
        if let state, let retry = ScheduleRules.pendingRetry(task, state: state) {
            result["pendingRetry"] = ["at": localISO.string(from: retry.at), "attempt": retry.attempt.number, "of": retry.attempt.total]
        }
        // lastRun is the newest record, which may be a skip; lastAttempt the newest run that actually tried to run.
        if let last = state?.history.last { result["lastRun"] = runSummary(last) }
        if let attempt = state?.lastAttempt { result["lastAttempt"] = runSummary(attempt) }
        result["running"] = state?.current.map { schedulerOnline || verifiedLiveProcess($0) } ?? false
        return result
    }

    private static func runSummary(_ record: RunRecord) -> [String: Any] {
        var run: [String: Any] = ["status": record.status.rawValue, "startedAt": localISO.string(from: record.startedAt),
                                  "durationSeconds": RunRecord.displaySeconds(record.duration) ?? 0,
                                  "trigger": record.trigger.rawValue]
        if let code = record.exitCode { run["exitCode"] = Int(code) }
        if let signal = record.signal { run["signal"] = Int(signal) }
        if let summary = record.summary { run["summary"] = summary }
        if let retry = record.retry { run["retry"] = retry.label }
        if let count = record.skippedCount { run["skippedCount"] = count }
        if let log = record.logPath { run["log"] = log }
        return run
    }

    private static func verifiedLiveProcess(_ run: CurrentRun) -> Bool {
        guard let pid = run.pid, pid > 1, let seconds = run.pidStartSeconds, seconds > 0,
              let microseconds = run.pidStartMicroseconds, let info = ProcessService.details(pid) else { return false }
        return info.pbi_uid == getuid() && info.pbi_start_tvsec == seconds && info.pbi_start_tvusec == microseconds &&
            info.pbi_status != UInt32(SZOMB) && info.pbi_status != UInt32(SSTOP)
    }

    /// Local time with offset, e.g. 2026-12-02T03:00:00+03:00.
    static var localISO: ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = .current
        return formatter
    }

    static func json(_ value: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
    }

    private static func appliesNote(_ environment: Environment) -> String {
        environment.isAppRunning() ? "\nSaved. The running app reloads changes asynchronously."
            : "\nSaved. Processes reads the change when it starts."
    }

    enum Failure: LocalizedError {
        case usage(String), invalid([String]), concurrentEdit, staleTask
        var errorDescription: String? {
            switch self {
            case .usage(let message): message
            case .invalid(let errors): "Task not saved:\n- " + errors.joined(separator: "\n- ")
            case .staleTask: "The task was replaced while it was being validated. Review the current task and try again."
            case .concurrentEdit: "The task changed while it was being validated. Try again."
            }
        }
    }

    static let guide = """
    Processes — background tasks from the command line (for people and coding agents)

    Binary: /Applications/Processes.app/Contents/MacOS/ProcessesMenu
    Never edit ~/Library/Application Support/Processes/tasks.json directly while the app runs: use these commands.
    They validate, lock and save the file. A running app reloads the changes asynchronously.

      --tasks-help                 this text
      --list-tasks                 JSON: id, name, enabled, schedule, argv, folder, needsNetwork, keepAwake,
                                   onlyOnACPower, keychainEnvironment (service/account references, never values),
                                   nextRun, lastRun (newest record, may be a skip with skippedCount),
                                   lastAttempt (newest run that was not skipped), running,
                                   retry, pendingRetry (time and number of a retry after a failure),
                                   problems (a task with problems is never run; fix it with --update-task)
      --add-task <file.json|->     add one task from a JSON object (- reads stdin); prints the saved task with nextRun
      --add-task --name NAME SCHEDULE [options] -- EXECUTABLE [ARGUMENTS…]
                                   the same in one command, without JSON (see "Quick add" below)
      --update-task <file.json|->  change a task: give "id" plus only the fields to change
      --enable-task <id>           --disable-task <id>           --remove-task <id> (also deletes its logs)
      --run-task <id>              run now (the app must be running)
      --history <id> [--limit N] [--json]
                                   runs, newest first: result, start, duration, exit code or signal, trigger
                                   (scheduled, catch-up, manual, retry 1/3; JSON: trigger catchUp … and triggerLabel),
                                   STATUS summary, log path; index 0 is a run in progress (Waiting for network,
                                   Starting or Running; JSON phase), 1 the newest finished run
      --log <id> [--run <run id or index>] [--tail N]
                                   print a run's log (default: the latest run with a log, last 50 lines;
                                   --tail 0 prints the whole log, at most its last 5 MB)

    Task JSON (required: name, workingDirectory, schedule, and executable or script; the // notes below are
    explanations only and must not appear in real input):
      {
        "name": "Daily report",
        "executable": "gh",                      // absolute path or a name found in PATH; no shell involved
        "arguments": ["workflow", "run", "report.yml"],   // one array element per argument
        "workingDirectory": "~/projects/reports",   // absolute path; ~ expands to the home folder
        "schedule": {"daily": {"hour": 12, "minute": 0}},
        "needsNetwork": true,                    // optional, default false: waits up to 60 s for a network
        "timeoutMinutes": 15,                    // optional, default 15 (1–1440)
        "catchUpLimitHours": 6,                  // optional: skip a missed run older than this; default always catch up once
        "retry": {"count": 3, "delayMinutes": 5}, // optional: after Failed or Could not start, retry 1–5 times, 1–60 min apart
        "enabled": true,                         // optional, default true
        "environment": {"MODE": "fast"},         // optional; never secrets
        "keychainEnvironment": {"GH_TOKEN": {"service": "github", "account": "me"}},
                                                 // optional: variables read from login Keychain generic passwords at launch
        "keepAwake": true,                       // optional, default false: keep the Mac from idle sleep while it runs
        "onlyOnACPower": true,                   // optional, default false: scheduled runs on battery are Skipped
        "path": "/opt/homebrew/bin:/usr/bin:/bin", // optional; default /opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin
        "id": "daily-report"                     // optional; a UUID is generated otherwise
      }
    Schedules (local time):
      {"interval": {"minutes": 90}}                               every N minutes (use 60·N for hours)
      {"interval": {"minutes": 15, "alignToClock": true}}         on the clock: :00, :15, :30, :45 from local midnight
                                                                  (the interval must divide 24 h: 5, 10, 15, 30 min, 1, 2, 6 h …)
      {"daily": {"hour": 12, "minute": 0}}                        every day
      {"weekly": {"weekdays": [2, 4, 6], "hour": 9, "minute": 30}}  1 = Sunday, 2 = Monday … 7 = Saturday
    Shell only when needed: "mode": "shell", "script": "cd sub && make report" (runs /bin/zsh -c <script>).

    Quick add (flags instead of JSON; everything after -- is argv, one shell word per argument, no shell involved):
      SCHEDULE, exactly one:  --every 15m | 2h | 1d | 90   [--on-the-clock]
                              --daily 09:30
                              --weekly mon,wed,fri | weekdays | weekends  --at 09:30
      options:  --in DIR (default: the current directory)   --id ID   --shell "script" (instead of -- argv)
                --network   --timeout MIN   --catch-up-limit HOURS   --retry COUNT[/MINUTES] (default 5 min apart)
                --keep-awake   --ac-only   --env NAME=value (repeat)   --keychain NAME=service/account (repeat)
                --path PATH   --disabled
                --run      run once right after saving (the app must be running)
                --dry-run  validate and print argv, folder and nextRun without saving
      Example:
        ProcessesMenu --add-task --name "Daily report" --daily 12:00 --in ~/projects/reports --network \\
          -- /opt/homebrew/bin/gh workflow run report.yml

    Rules:
      - With Processes closed, "running" is true only for a verified surviving process.
      - Runs as the current user. sudo/doas are refused. Do not put passwords or tokens in arguments or environment
        (names ending in TOKEN, PASSWORD, API_KEY, SECRET … and arguments like --token=… are refused; names ending in
        _FILE, _DIR or _PATH are fine). Use "keychainEnvironment" for secrets: only the Keychain service/account is
        stored; the value is read when the run starts and passed to the command only. The user creates the item:
          security add-generic-password -s <service> -a <account> -w     (prompts for the value)
        A missing or denied item makes the run "Could not start" (launchFailed). macOS may ask the user once to allow
        Processes to read the item. A name must not be in both "environment" and "keychainEnvironment".
      - A missed run (sleep, shutdown, app closed) runs once when the app is back; overlapping runs are skipped.
      - Retries (with "retry") follow Failed and Could not start only (also of a Run now), never Timed out, Stopped
        or Interrupted. They do not use up a scheduled run. A pending retry is dropped by a regular run that comes due,
        Run now, disabling, a change of the command, folder, PATH, environment or Keychain references, or a retry count
        that no longer covers it; an "onlyOnACPower" task drops a retry that comes due on battery. Only the last
        failure of a retry chain is notified.
      - Exit code 0 = success. The last stdout line "STATUS: <text>" (or, without one, the last such stderr line)
        is shown as the run's summary.
      - Logs: ~/Library/Application Support/Processes/Logs/ (a separate directory per task, one file per run, 5 MB cap, newest 50 kept).
      - Before adding, show the user the exact argv and folder from the command's output, and ask before enabling
        anything destructive. --add-task prints nextRun; --dry-run shows the same without saving.
      - --list-tasks, --history and --log only read: they never write files or wait for the app.
        They exit 1 with a message for an unknown id, a task without runs or a missing log.

    Example:
      echo '{"name":"Hello","executable":"/bin/echo","arguments":["hi"],"workingDirectory":"/tmp",
             "schedule":{"interval":{"minutes":60}}}' | /Applications/Processes.app/Contents/MacOS/ProcessesMenu --add-task -
    """
}

import Foundation
import Testing
@testable import ProcessesMenu

// `--add-task` with flags: the one-command form agents use. Nothing is launched.

@Suite(.serialized) @MainActor
final class TaskCLIQuickAddChecks {
    private let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("processes-quick-\(UUID().uuidString)")
    private var posted: [(name: String, userInfo: [String: String]?)] = []

    deinit { try? FileManager.default.removeItem(at: root) }

    private var store: TaskStore { TaskStore(directory: root.appendingPathComponent("Support")) }

    private func cli(_ arguments: [String], running: Bool = false) -> TaskCLI.Result {
        var environment = TaskCLI.Environment(store: store)
        environment.isAppRunning = { running }
        environment.currentDirectory = { "/tmp" }
        environment.post = { [weak self] name, _, info in self?.posted.append((name, info)) }
        return TaskCLI.run(["ProcessesMenu", "--add-task"] + arguments, environment: environment)
    }

    private func object(_ result: TaskCLI.Result) throws -> [String: Any] {
        let json = String(result.output[..<(result.output.range(of: "\n}")?.upperBound ?? result.output.endIndex)])
        return try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any], "output: \(result.output)")
    }

    private func savedTasks() -> [TaskDefinition] {
        if case .loaded(let config) = store.loadConfig(readOnly: true) { return config.tasks }
        return []
    }

    @Test func savesArgvFolderScheduleAndPrintsNextRun() throws {
        let result = cli(["--name", "Report", "--weekly", "mon,wed,fri", "--at", "09:30", "--in", "/tmp", "--network",
                          "--retry", "3/10", "--timeout", "30", "--keep-awake", "--ac-only", "--env", "MODE=fast",
                          "--keychain", "GH_TOKEN=github/me", "--id", "report", "--", "/bin/echo", "hello world", "--flag"])
        #expect(result.code == 0, "\(result.output)")
        let summary = try object(result)
        #expect(summary["argv"] as? [String] == ["/bin/echo", "hello world", "--flag"], "arguments after -- are argv verbatim")
        #expect(summary["nextRun"] != nil, "the saved task reports nextRun without a separate --list-tasks")
        let task = try #require(savedTasks().first)
        #expect(task.id == "report" && task.name == "Report" && task.workingDirectory == "/tmp")
        #expect(task.schedule == .weekly(weekdays: [2, 4, 6], hour: 9, minute: 30))
        #expect(task.needsNetwork && task.keepAwake && task.onlyOnACPower && task.timeoutMinutes == 30)
        #expect(task.retry == TaskRetryPolicy(count: 3, delayMinutes: 10))
        #expect(task.environment == ["MODE": "fast"])
        #expect(task.keychainEnvironment == ["GH_TOKEN": KeychainRef(service: "github", account: "me")])
        #expect(posted.contains { $0.name == TaskCLI.changedNotification }, "the running app is told to reload")
    }

    @Test func intervalsShellDefaultFolderAndDisabled() throws {
        #expect(cli(["--name", "A", "--every", "15m", "--on-the-clock", "--", "/bin/echo"]).code == 0)
        #expect(cli(["--name", "B", "--every", "2h", "--shell", "echo $HOME", "--disabled"]).code == 0)
        #expect(cli(["--name", "C", "--daily", "07:05", "--", "/bin/echo"]).code == 0)
        let tasks = savedTasks()
        #expect(tasks.count == 3)
        #expect(tasks[0].schedule == .interval(minutes: 15, alignToClock: true) && tasks[0].workingDirectory == "/tmp",
                "the folder defaults to the current directory")
        #expect(tasks[1].mode == .shell && tasks[1].script == "echo $HOME" && !tasks[1].enabled && tasks[1].schedule == .interval(minutes: 120))
        #expect(tasks[2].schedule == .daily(hour: 7, minute: 5))
        #expect(try TaskCLIQuickAdd.parseInterval("1d") == 1440 && TaskCLIQuickAdd.parseInterval("90") == 90)
        #expect(try TaskCLIQuickAdd.parseWeekdays("weekdays") == [2, 3, 4, 5, 6] && TaskCLIQuickAdd.parseWeekdays("Sun,SAT") == [1, 7])
    }

    @Test func dryRunValidatesWithoutSaving() throws {
        let result = cli(["--name", "Preview", "--daily", "12:00", "--dry-run", "--", "/bin/echo", "x"])
        #expect(result.code == 0 && result.output.contains("Dry run: nothing saved."), "\(result.output)")
        #expect(try object(result)["nextRun"] != nil, "a dry run shows when the task would first run")
        #expect(savedTasks().isEmpty && !FileManager.default.fileExists(atPath: root.appendingPathComponent("Support/tasks.json").path))
        let refused = cli(["--name", "Bad", "--daily", "12:00", "--dry-run", "--", "/bin/echo", "--token=abc"])
        #expect(refused.code == 1 && refused.output.contains("Task not saved"), "a dry run applies the same validation")
    }

    @Test func runAfterSavingNeedsTheApp() throws {
        let offline = cli(["--name", "Offline", "--every", "1h", "--run", "--", "/bin/echo"])
        #expect(offline.code == 0 && offline.output.contains("Not run: Processes is not running"))
        #expect(!posted.contains { $0.name == TaskCLI.runNotification })
        let online = cli(["--name", "Online", "--every", "1h", "--id", "online", "--run", "--", "/bin/echo"], running: true)
        #expect(online.code == 0 && online.output.contains("Run requested"), "\(online.output)")
        let request = try #require(posted.last { $0.name == TaskCLI.runNotification })
        let saved = try #require(savedTasks().first { $0.id == "online" })
        #expect(TaskCLI.RunRequest(userInfo: request.userInfo) == TaskCLI.RunRequest(task: saved),
                "the run request names the saved generation")
    }

    @Test func usageErrors() {
        let cases: [([String], String)] = [
            (["--name", "X", "--", "/bin/echo"], "Give a schedule"),
            (["--name", "X", "--daily", "09:00", "--every", "1h", "--", "/bin/echo"], "only one of"),
            (["--name", "X", "--daily", "25:00", "--", "/bin/echo"], "24-hour time"),
            (["--name", "X", "--weekly", "mon", "--", "/bin/echo"], "needs --at"),
            (["--name", "X", "--weekly", "funday", "--at", "09:00", "--", "/bin/echo"], "days like"),
            (["--name", "X", "--daily", "09:00", "--on-the-clock", "--", "/bin/echo"], "only with --every"),
            (["--name", "X", "--daily", "09:00"], "after --"),
            (["--name", "X", "--daily", "09:00", "--shell", "ls", "--", "/bin/echo"], "not both"),
            (["--daily", "09:00", "--", "/bin/echo"], "--name is required"),
            (["--name", "X", "--daily", "09:00", "--bogus", "--", "/bin/echo"], "Unknown --add-task option"),
            (["--name", "X", "--daily", "09:00", "--env", "NOEQUALS", "--", "/bin/echo"], "NAME=value"),
            (["--name", "X", "--every", "7m", "--on-the-clock", "--", "/bin/echo"], "divides 24 hours"),
        ]
        for (arguments, message) in cases {
            let result = cli(arguments)
            #expect(result.code == 1 && result.output.contains(message), "\(arguments) → \(result.output)")
        }
        #expect(savedTasks().isEmpty, "a refused quick add saves nothing")
        #expect(TaskCLIQuickAdd.isFlagForm(["--name"]) && !TaskCLIQuickAdd.isFlagForm(["-"]) && !TaskCLIQuickAdd.isFlagForm(["task.json"]))
    }
}

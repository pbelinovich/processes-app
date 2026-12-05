import Foundation
import Darwin
import Testing
@testable import ProcessesMenu

// The command line agents use: validation, partial updates, locking with the app, reload. Nothing is launched.

private struct NoLauncher: TaskLauncher {
    func launch(_ request: LaunchRequest) throws -> any RunningTask { throw LaunchFailure(message: "checks never launch") }
    func adopt(pid: pid_t, seconds: UInt64, microseconds: UInt64, timeout: TimeInterval, logURL: URL?, marker: String?) -> (any RunningTask)? { nil }
}

private struct Online: NetworkWaiter { func waitForNetwork(timeout: TimeInterval) async -> Bool { true } }

private final class Posted: @unchecked Sendable { var items: [(name: String, scope: String, userInfo: [String: String]?)] = [] }

private final class RecordingCLILauncher: TaskLauncher, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [LaunchRequest] = []
    var requests: [LaunchRequest] { lock.withLock { recorded } }

    func launch(_ request: LaunchRequest) throws -> any RunningTask {
        lock.withLock { recorded.append(request) }
        throw LaunchFailure(message: "The CLI fixture never launches a subprocess.")
    }

    func adopt(pid: pid_t, seconds: UInt64, microseconds: UInt64, timeout: TimeInterval, logURL: URL?, marker: String?) -> (any RunningTask)? {
        nil
    }
}

private actor HeldCLINetwork: NetworkWaiter {
    private var available = false
    private var waiter: CheckedContinuation<Bool, Never>?

    func waitForNetwork(timeout: TimeInterval) async -> Bool {
        if available { return true }
        return await withCheckedContinuation { waiter = $0 }
    }

    func release() {
        available = true
        waiter?.resume(returning: true)
        waiter = nil
    }
}

/// The CLI as an agent calls it, against one store, with recorded notifications and a switchable app.
@MainActor
private final class CLIHarness {
    let store: TaskStore
    let posted = Posted()
    var input = Data()
    var running = true
    var validate: (TaskDefinition) -> [String] = { $0.validationErrors }

    init(store: TaskStore) { self.store = store }

    func cli(_ arguments: String..., stdin: String? = nil) -> TaskCLI.Result {
        if let stdin { input = Data(stdin.utf8) }
        var environment = TaskCLI.Environment(store: store)
        let input = self.input
        environment.readInput = { _ in input }
        environment.validate = validate
        let running = self.running
        environment.isAppRunning = { running }
        let posted = self.posted
        environment.post = { posted.items.append(($0, $1, $2)) }
        return TaskCLI.run(["ProcessesMenu"] + arguments, environment: environment)
    }
}

@Suite(.serialized) @MainActor
final class TaskCLIChecks {
    private let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("processes-cli-\(UUID().uuidString)")
    private let work: URL

    init() throws {
        work = root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    /// Delivered CLI Run waits behind an edit, uses the latest same-generation command, and rejects active, legacy-stale,
    /// UUID-stale, and ambiguous requests.
    @Test func deliveredRunsWaitBehindEditAndRejectStaleRequests() async throws {
        let directory = root.appendingPathComponent("run-delivery")
        let store = TaskStore(directory: directory)
        let launcher = RecordingCLILauncher()
        let network = HeldCLINetwork()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let scheduler = TaskScheduler(store: store, launcher: launcher, network: network, now: { now })
        var legacy = TaskDefinition(name: "Legacy run", executable: "/bin/echo", arguments: ["before edit"],
                                    workingDirectory: work.path, schedule: .interval(minutes: 60))
        legacy.id = "queued-run"
        legacy.needsNetwork = true
        try store.save(TaskConfig(tasks: [legacy]))
        await scheduler.start()

        var userInfo: [String: String]?
        func postRun() throws -> TaskCLI.RunRequest {
            userInfo = nil
            let result = TaskCLI.run(["ProcessesMenu", "--run-task", legacy.id], environment: .init(
                store: store, isAppRunning: { true }, post: { name, scope, received in
                    expect(name == TaskCLI.runNotification && scope == store.notificationScope, "the run uses the store's notification scope")
                    userInfo = received
                }))
            expect(result.code == 0 && result.output.hasPrefix("Requested."), "CLI confirms the request was sent")
            return try #require(TaskCLI.RunRequest(userInfo: userInfo))
        }

        expect(TaskCLI.RunRequest(userInfo: ["taskID": legacy.id]) == nil &&
               TaskCLI.RunRequest(userInfo: ["taskID": legacy.id, "creationID": "invalid"]) == nil &&
               TaskCLI.RunRequest(userInfo: ["taskID": legacy.id, "creationID": NSNull()]) == nil &&
               TaskCLI.RunRequest(userInfo: ["creationID": "legacy"]) == nil, "ambiguous and malformed payloads cannot reach the engine")
        let legacyRequest = try postRun()
        expect(legacyRequest.id == legacy.id && legacyRequest.creationID == nil && userInfo?["creationID"] == "legacy",
               "the CLI explicitly identifies a legacy nil generation")

        let lockPath = store.directory.appendingPathComponent(".tasks.lock").path
        let held = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        expect(held >= 0 && flock(held, LOCK_EX | LOCK_NB) == 0, "hold the config lock for an editor update")
        defer { close(held) }
        var edited = legacy
        edited.arguments = ["after edit"]
        var editStarted = false
        var editFinished = false
        let edit = Task { @MainActor in
            editStarted = true
            defer { editFinished = true }
            try await scheduler.update(edited, original: legacy)
        }
        while !editStarted { await Task.yield() }

        let requestDuringEdit = try postRun()
        var deliveryFinished = false
        let delivery = Task { @MainActor in
            defer { deliveryFinished = true }
            try await scheduler.runFromCLI(requestDuringEdit)
        }
        try await Task.sleep(for: .milliseconds(80))
        expect(!editFinished && !deliveryFinished && launcher.requests.isEmpty, "a delivered CLI Run waits behind the in-flight edit")
        expect(flock(held, LOCK_UN) == 0, "release the edit lock")
        try await edit.value
        try await delivery.value
        do {
            try await scheduler.runFromCLI(legacyRequest)
            Issue.record("a second request was accepted during an active run")
        } catch TaskScheduler.EditError.runAlreadyActive {}
        await network.release()
        await scheduler.waitUntilIdle()
        expect(launcher.requests.map(\.argv) == [["/bin/echo", "after edit"]],
               "the request runs once, using the latest command from the same generation")

        func recreate() throws -> TaskDefinition {
            _ = try store.modify(now: { now }) { $0.tasks.removeAll() }
            return try #require(try store.modify(now: { now }) { $0.tasks.append(legacy) }.tasks.first)
        }
        let generated = try recreate()
        do {
            try await scheduler.runFromCLI(legacyRequest)
            Issue.record("a legacy request ran a newly generated task")
        } catch TaskScheduler.EditError.staleTask {}
        expect(scheduler.tasks.first?.creationID == generated.creationID && launcher.requests.count == 1,
               "a legacy request is rejected against the latest on-disk generation")

        let uuidRequest = try postRun()
        expect(uuidRequest.creationID == generated.creationID && uuidRequest.creationID != nil, "a UUID generation survives CLI transport")
        try await scheduler.runFromCLI(uuidRequest)
        await scheduler.waitUntilIdle()
        expect(launcher.requests.count == 2, "a matching UUID request reaches launch")

        let replacement = try recreate()
        do {
            try await scheduler.runFromCLI(uuidRequest)
            Issue.record("a request ran the replacement task")
        } catch TaskScheduler.EditError.staleTask {}
        expect(replacement.creationID != generated.creationID && launcher.requests.count == 2,
               "the stale UUID request never reaches launch for a reused task ID")
    }

    /// The scheduler lifetime lock identifies only its own store; the config lock has a bounded wait.
    @Test func schedulerAndConfigLocks() throws {
        let store = TaskStore(directory: root.appendingPathComponent("support"))
        let otherStore = TaskStore(directory: root.appendingPathComponent("other-support"))
        guard let owner = try store.acquireSchedulerLock() else { Issue.record("initial scheduler lock refused"); return }
        do {
            defer { close(owner) }
            let duplicate = try store.acquireSchedulerLock(patience: .milliseconds(100))
            expect(duplicate == nil && store.hasScheduler && !otherStore.hasScheduler, "the lock identifies only this store's scheduler")
            guard let otherOwner = try otherStore.acquireSchedulerLock() else { Issue.record("another store was locked"); return }
            close(otherOwner)
        }
        expect(!store.hasScheduler, "closing the lifetime lock allows another scheduler")
        do {
            let lockPath = store.directory.appendingPathComponent(".tasks.lock").path
            let held = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            expect(held >= 0 && flock(held, LOCK_EX | LOCK_NB) == 0, "hold an independent config lock")
            defer { close(held) }
            let start = ContinuousClock.now
            do {
                _ = try store.modify(lockTimeout: .milliseconds(80)) { _ in
                    Issue.record("a contended edit entered the transaction")
                }
                Issue.record("the contended edit succeeded")
            } catch TaskStore.Failure.configLockTimedOut {}
            let elapsed = ContinuousClock.now - start
            expect(elapsed >= .milliseconds(70) && elapsed < .seconds(1), "the config lock has a bounded wait")
        }
    }

    /// CLI scheduler probes never make a launching app quit.
    @Test nonisolated func cliProbesNeverMakeLaunchingAppQuit() throws {
        // TASK-R6-1: a CLI probe holding its shared lock while the app launches must not make the app quit.
        let probeStore = TaskStore(directory: root.appendingPathComponent("probe-support"))
        try probeStore.prepareDirectory(probeStore.directory)
        let lockPath = probeStore.directory.appendingPathComponent(".scheduler.lock").path
        let probe = open(lockPath, O_CREAT | O_RDONLY | O_CLOEXEC, 0o600)
        expect(probe >= 0 && flock(probe, LOCK_SH | LOCK_NB) == 0, "a probe holds the shared lock")
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(150)) { close(probe) }
        let probing = DispatchWorkItem {
            for _ in 0..<200 { _ = probeStore.hasScheduler }
        }
        DispatchQueue.global().async(execute: probing)
        guard let owner = try probeStore.acquireSchedulerLock() else {
            Issue.record("a concurrent CLI probe made the launching scheduler give up")
            probing.wait()
            return
        }
        probing.wait()
        expect(probeStore.hasScheduler, "the scheduler owns the lock after the probe")
        close(owner)
    }

    /// Help is self-contained; misspelled and unknown options are CLI usage errors; closed stdin is an input error.
    @Test func helpUsageErrorsAndClosedStdin() {
        let store = TaskStore(directory: root.appendingPathComponent("support"))
        let h = CLIHarness(store: store)
        // Help is self-contained.
        let help = h.cli("--tasks-help")
        expect(help.code == 0 && help.output.contains("--add-task") && help.output.contains("\"weekly\""), "guide printed")
        expect(TaskCLI.isInvocation(["ProcessesMenu", "--list-task"]) && h.cli("--list-task").code == 2,
               "a misspelled task option is a CLI usage error")
        for option in ["--list-taks", "--unknown", "--enable-login-itme"] {
            expect(TaskCLI.isInvocation(["ProcessesMenu", option]) && h.cli(option).code == 2, "unknown long options cannot reach GUI startup")
        }
        expect(h.cli("--list-tasks", "extra").code == 2 && h.cli("--wrong", "--list-tasks").code == 2,
               "only the expected task arguments are accepted")
        expect(!TaskCLI.isInvocation(["ProcessesMenu", "--enable-login-item"]), "other app options keep their own dispatch")

        do {
            // Reads from stdin fail with EBADF as if it were closed. Descriptor 0 stays occupied (by a write-only
            // /dev/null) instead of being closed: tests run concurrently in one process, and a free descriptor 0
            // would be handed to another test's open() and then replaced by the restore below.
            let savedStdin = dup(STDIN_FILENO)
            let writeOnly = open("/dev/null", O_WRONLY | O_CLOEXEC)
            expect(savedStdin >= 0 && writeOnly >= 0 && dup2(writeOnly, STDIN_FILENO) == STDIN_FILENO, "prepare unreadable stdin")
            close(writeOnly)
            defer { _ = dup2(savedStdin, STDIN_FILENO); close(savedStdin) }
            let result = TaskCLI.run(["ProcessesMenu", "--add-task", "-"], environment: TaskCLI.Environment(store: store))
            expect(result.code == 1 && result.output.hasPrefix("Error:"), "closed stdin is reported as a CLI input error")
        }
    }

    /// Read-only task commands leave the support directory untouched.
    @Test func readOnlyCommandsLeaveSupportDirectoryUntouched() async throws {
        // TASK-R6-7: read-only commands never write backups or any other file.
        let store = TaskStore(directory: root.appendingPathComponent("support"))
        let h = CLIHarness(store: store)
        let scheduler = TaskScheduler(store: store, launcher: NoLauncher(), network: Online())
        await scheduler.start()
        let added = h.cli("--add-task", "-", stdin: """
        {"id": "hello", "name": "Hello", "executable": "echo", "arguments": ["a b", "c"], "workingDirectory": "\(work.path)",
         "schedule": {"interval": {"minutes": 60}}}
        """)
        expect(added.code == 0, "added: \(added.output)")
        await scheduler.reloadFromDisk()
        let saved = try #require(scheduler.tasks.first)
        func files() -> [String: Data] {
            let names = (try? FileManager.default.subpathsOfDirectory(atPath: store.directory.path)) ?? []
            var result: [String: Data] = [:]
            for name in names { result[name] = (try? Data(contentsOf: store.directory.appendingPathComponent(name))) ?? Data() }
            return result
        }
        let goodConfig = try TaskStore.encoder.encode(TaskConfig(tasks: [saved]))
        try store.write(goodConfig, to: store.configURL)
        let goodState = try? Data(contentsOf: store.stateURL)
        try store.write(Data(#"{"version":1,"tasks":{"x":{"anchor":"bad"}}}"#.utf8), to: store.stateURL)
        var before = files()
        let listedDamagedState = h.cli("--list-tasks")
        expect(listedDamagedState.code == 0 && files() == before,
               "--list-tasks with damaged state.json writes nothing: \(listedDamagedState) \(Set(files().keys).symmetricDifference(before.keys))")
        try store.write(Data("{read-only damage".utf8), to: store.configURL)
        before = files()
        expect(h.cli("--list-tasks").code == 1 && files() == before, "--list-tasks with damaged tasks.json writes no backup")
        expect(h.cli("--run-task", saved.id).code == 1 && files() == before, "--run-task with damaged tasks.json writes no backup")
        try store.write(goodConfig, to: store.configURL)
        if let goodState { try store.write(goodState, to: store.stateURL) } else { unlink(store.stateURL.path) }
    }

    /// Task CLI (help, minimal JSON with defaults, refusals, partial update, locked merge with app edits, enable/disable/remove,
    /// list, run request, damaged file untouched, live reload).
    @Test func taskCLIEndToEnd() async throws {
        let store = TaskStore(directory: root.appendingPathComponent("support"))
        let otherStore = TaskStore(directory: root.appendingPathComponent("other-support"))
        let h = CLIHarness(store: store)
        // A running app with a scheduler over the same files.
        let scheduler = TaskScheduler(store: store, launcher: NoLauncher(), network: Online())
        await scheduler.start()

        // Minimal JSON: defaults fill the rest; argv is reported back.
        let added = h.cli("--add-task", "-", stdin: """
        {"id": "hello", "name": "Hello", "executable": "echo", "arguments": ["a b", "c"], "workingDirectory": "\(work.path)",
         "schedule": {"interval": {"minutes": 60}}}
        """)
        expect(added.code == 0 && added.output.contains("\"/bin/echo\"") && added.output.contains("\"a b\"") && added.output.contains("Saved."), "added: \(added.output)")
        expect(h.posted.items.last?.name == TaskCLI.changedNotification && h.posted.items.last?.scope == store.notificationScope
               && h.posted.items.last?.scope != otherStore.notificationScope, "only the matching store is told to reload")
        await scheduler.reloadFromDisk()
        expect(scheduler.tasks.map(\.id) == ["hello"] && scheduler.runtime("hello") != nil && scheduler.nextRun("hello") != nil,
               "the running app picks up the new task with a schedule")
        var editTime = Date(timeIntervalSince1970: 1_800_000_000)
        var datedEdit = TaskCLI.Environment(store: store, now: { editTime })
        datedEdit.readInput = { _ in
            editTime += 601
            return Data(#"{"id":"hello","schedule":{"interval":{"minutes":1}}}"#.utf8)
        }
        expect(TaskCLI.run(["ProcessesMenu", "--update-task", "-"], environment: datedEdit).code == 0, "delayed input edit succeeded")
        guard case .loaded(let stamped) = store.loadConfig() else { Issue.record("config loads"); return }
        expect(stamped.tasks[0].scheduleRevision?.effectiveAt == editTime, "the edit is dated after input arrives")
        let saved = scheduler.tasks[0]
        expect(saved.timeoutMinutes == 15 && saved.enabled && !saved.needsNetwork && saved.mode == .direct, "documented defaults")

        // Refusals: duplicate, sudo, secret, bad schedule, missing folder, malformed JSON, unknown id.
        for (json, fragment) in [
            (#"{"id":"hello","name":"x","executable":"/bin/echo","workingDirectory":"/tmp","schedule":{"daily":{"hour":1,"minute":0}}}"#, "already exists"),
            (#"{"name":"x","executable":"sudo","arguments":["ls"],"workingDirectory":"/tmp","schedule":{"daily":{"hour":1,"minute":0}}}"#, "sudo"),
            (#"{"name":"x","executable":"/bin/echo","environment":{"GH_TOKEN":"1"},"workingDirectory":"/tmp","schedule":{"daily":{"hour":1,"minute":0}}}"#, "secret"),
            (#"{"name":"x","executable":"/bin/echo","workingDirectory":"/tmp","schedule":{"daily":{"hour":25,"minute":0}}}"#, "schedule"),
            (#"{"name":"x","executable":"/bin/echo","workingDirectory":"/no/such/folder","schedule":{"daily":{"hour":1,"minute":0}}}"#, "folder"),
            (#"{"name":"x","executable":"/bin/echo","workingDirectory":".","schedule":{"daily":{"hour":1,"minute":0}}}"#, "absolute path"),
            (#"{"name":"x","executable":"/bin/echo","arguments":["left\u0000right"],"workingDirectory":"/tmp","schedule":{"daily":{"hour":1,"minute":0}}}"#, "NUL"),
            (#"{"name":"x","executable":"/bin/echo","environment":{"MODE":"left\u0000right"},"workingDirectory":"/tmp","schedule":{"daily":{"hour":1,"minute":0}}}"#, "NUL"),
            (#"{"name":"x","workingDirectory":"/tmp"}"#, "schedule"),
            ("not json", "Error"),
        ] {
            let result = h.cli("--add-task", "-", stdin: json)
            expect(result.code == 1 && result.output.localizedCaseInsensitiveContains(fragment), "refused (\(fragment)): \(result.output)")
        }
        expect(h.cli("--remove-task", "nope").code == 1, "unknown id refused")

        // Partial update keeps other fields.
        let updated = h.cli("--update-task", "-", stdin: #"{"id":"hello","schedule":{"daily":{"hour":7,"minute":15}},"needsNetwork":true}"#)
        expect(updated.code == 0, "update: \(updated.output)")
        await scheduler.reloadFromDisk()
        expect(scheduler.tasks[0].schedule == .daily(hour: 7, minute: 15) && scheduler.tasks[0].needsNetwork
               && scheduler.tasks[0].arguments == ["a b", "c"], "only given fields change")
        var validationCount = 0
        h.validate = { candidate in
            let fd = open(store.directory.appendingPathComponent(".tasks.lock").path, O_RDWR | O_CLOEXEC)
            expect(fd >= 0, "edit lock exists")
            expect(flock(fd, LOCK_EX | LOCK_NB) == 0, "CLI directory validation runs outside the config lock")
            close(fd)
            validationCount += 1
            if validationCount == 1 {
                do { _ = try store.modify { $0.tasks[0].enabled = false } } catch { Issue.record(error) }
            }
            return candidate.validationErrors
        }
        let raced = h.cli("--update-task", "-", stdin: #"{"id":"hello","name":"Updated concurrently"}"#)
        h.validate = { $0.validationErrors }
        guard case .loaded(let concurrent) = store.loadConfig() else { Issue.record("config loads"); return }
        expect(raced.code == 0 && validationCount == 2 && concurrent.tasks[0].name == "Updated concurrently"
               && !concurrent.tasks[0].enabled, "a concurrent edit is retained and validation retries without the lock")
        expect(h.cli("--enable-task", "hello").code == 0, "restore task for later checks")
        let opened = scheduler.tasks[0]
        var edited = opened
        edited.name = "From the editor"
        let commandChange = h.cli("--update-task", "-", stdin: #"{"id":"hello","enabled":false,"arguments":["CLI argument"]}"#)
        expect(commandChange.code == 0, "a CLI edit lands while the editor is open")
        try await scheduler.update(edited, original: opened)
        expect(scheduler.tasks[0].name == "From the editor" && !scheduler.tasks[0].enabled
               && scheduler.tasks[0].arguments == ["CLI argument"], "saving a stale editor merges only its own changes")
        expect(h.cli("--enable-task", "hello").code == 0, "restore task after editor checks")

        for update in [
            #"{"id":"hello","path":"/usr/bin:/bin"}"#,
            #"{"id":"hello","environment":{"PATH":"/bin:/usr/bin"}}"#,
            #"{"id":"hello","workingDirectory":"\#(root.path)"}"#,
        ] {
            await scheduler.reloadFromDisk()
            let previewed = scheduler.tasks[0]
            var proposed = previewed
            proposed.arguments = ["editor argument"]
            expect(h.cli("--update-task", "-", stdin: update).code == 0, "CLI updates an execution input")
            do {
                try await scheduler.update(proposed, original: previewed)
                Issue.record("an execution input changed after the preview")
            } catch TaskScheduler.EditError.commandConflict(let latest) {
                expect(!latest.hasSameExecutionContext(as: previewed) && latest.arguments == previewed.arguments,
                       "the editor receives the latest task and the conflicting save is refused")
            }
        }
        await scheduler.reloadFromDisk()
        let overridden = scheduler.tasks[0]
        var renamed = overridden
        renamed.name = "Editor name with an unchanged effective PATH"
        expect(h.cli("--update-task", "-", stdin: #"{"id":"hello","path":"/usr/local/bin:/bin"}"#).code == 0,
               "the CLI changes the path shadowed by the environment override")
        try await scheduler.update(renamed, original: overridden)

        let oldTask = scheduler.tasks[0]
        h.validate = { candidate in
            var replacement = oldTask
            replacement.name = "Replacement"
            do {
                _ = try store.modify { $0.tasks.removeAll { $0.id == candidate.id } }
                _ = try store.modify { $0.tasks.append(replacement) }
            } catch { Issue.record(error) }
            return candidate.validationErrors
        }
        let staleUpdate = h.cli("--update-task", "-", stdin: #"{"id":"hello","name":"Stale CLI edit"}"#)
        h.validate = { $0.validationErrors }
        expect(staleUpdate.code == 1 && staleUpdate.output.contains("replaced"), "CLI update rejects a replacement during validation")
        var staleEdit = oldTask
        staleEdit.timeoutMinutes += 1
        let staleActions: [() async throws -> Void] = [
            { try await scheduler.update(staleEdit, original: oldTask) },
            { try await scheduler.setEnabled(oldTask, false) },
            { try await scheduler.delete(oldTask) },
        ]
        for action in staleActions {
            do {
                try await action()
                Issue.record("a stale action modified the replacement")
            } catch TaskScheduler.EditError.staleTask {}
        }
        guard case .loaded(let replacement) = store.loadConfig() else { Issue.record("config loads"); return }
        expect(replacement.tasks.first?.name == "Replacement" && replacement.tasks.first?.enabled == true
               && replacement.tasks.first?.timeoutMinutes == oldTask.timeoutMinutes, "replacement is unchanged")
        await scheduler.reloadFromDisk()

        // The app and the command line edit the same file without losing each other's changes.
        var second = TaskDefinition(name: "From app", executable: "/bin/echo", workingDirectory: work.path, schedule: .interval(minutes: 30))
        second.id = "app"
        let third = h.cli("--add-task", "-", stdin: #"{"id":"cli","name":"From CLI","executable":"/bin/echo","workingDirectory":"\#(work.path)","schedule":{"interval":{"minutes":5}}}"#)
        expect(third.code == 0, "third: \(third.output)")
        try await scheduler.add(second) // app has not reloaded yet: must not drop "cli"
        expect(Set(scheduler.tasks.map(\.id)) == ["hello", "cli", "app"], "app edit merges with the CLI edit: \(scheduler.tasks.map(\.id))")
        guard case .loaded(let disk) = store.loadConfig() else { Issue.record("config loads"); return }
        expect(Set(disk.tasks.map(\.id)) == ["hello", "cli", "app"], "file holds all three")

        // Enable/disable/remove and list.
        expect(h.cli("--disable-task", "cli").code == 0, "disable")
        await scheduler.reloadFromDisk()
        expect(scheduler.status("cli") == .disabled && scheduler.nextRun("cli") == nil, "disabled via CLI")
        let listed = h.cli("--list-tasks")
        let array = try #require(try JSONSerialization.jsonObject(with: Data(listed.output.utf8)) as? [[String: Any]])
        expect(array.count == 3 && array.contains { $0["id"] as? String == "hello" && $0["nextRun"] != nil }, "list has next runs: \(listed.output)")
        do {
            // One scheduler view still owns the pending claim. The offline view
            // must check the persisted PID and birth before reporting a run.
            let job = scheduler.tasks[0]
            let original = try store.loadState().file
            var snapshot = original
            let claimed = Date()
            snapshot.tasks[job.id]?.current = CurrentRun(runID: "claim", trigger: .manual, claimedAt: claimed)
            func listedAsRunning() throws -> Bool {
                try store.save(snapshot)
                let listing = h.cli("--list-tasks")
                let rows = try #require(try JSONSerialization.jsonObject(with: Data(listing.output.utf8)) as? [[String: Any]])
                return rows.first { $0["id"] as? String == job.id }?["running"] as? Bool == true
            }
            let onlineClaim = try listedAsRunning()
            h.running = false
            let offlineClaim = try listedAsRunning()
            expect(onlineClaim && !offlineClaim, "a PID-less pending claim is only running while its scheduler is online")
            let knownPID = getpid()
            let info = try #require(ProcessService.details(knownPID))
            snapshot.tasks[job.id]?.current = CurrentRun(runID: "survivor", trigger: .manual, claimedAt: claimed,
                                                        pid: knownPID, pidStartSeconds: info.pbi_start_tvsec,
                                                        pidStartMicroseconds: info.pbi_start_tvusec)
            let verified = try listedAsRunning()
            snapshot.tasks[job.id]?.current?.pidStartMicroseconds = info.pbi_start_tvusec + 1
            let reused = try listedAsRunning()
            expect(verified && !reused, "offline listing distinguishes a survivor from a bare or reused PID")
            try store.save(original)
            h.running = true
        }
        var stateLoads = 0
        _ = try TaskCLI.list(TaskCLI.Environment(store: store)) { store in
            stateLoads += 1
            return try store.loadState()
        }
        expect(stateLoads == 1, "all list rows share one runtime snapshot")
        expect(h.cli("--run-task", "hello").code == 0 && h.posted.items.last?.name == TaskCLI.runNotification
               && h.posted.items.last?.scope == store.notificationScope
               && TaskCLI.RunRequest(userInfo: h.posted.items.last?.userInfo) == scheduler.tasks.first { $0.id == "hello" }.map(TaskCLI.RunRequest.init(task:)),
               "scoped run request includes the observed creation identity")
        h.running = false
        expect(h.cli("--run-task", "hello").code == 1, "run needs the app")
        let disabledTask = try #require(scheduler.tasks.first { $0.id == "cli" })
        let disabledLogs = store.logDirectory(disabledTask.id, creationID: disabledTask.creationID)
        try store.prepareDirectory(disabledLogs)
        expect(h.cli("--remove-task", "cli").code == 0 && !FileManager.default.fileExists(atPath: disabledLogs.path),
               "remove without the app deletes logs too")
        h.running = true
        await scheduler.reloadFromDisk()
        expect(Set(scheduler.tasks.map(\.id)) == ["hello", "app"] && scheduler.runtime("cli") == nil, "removal applied")

        let old = try #require(scheduler.tasks.first { $0.id == "hello" })
        let oldLogs = store.logDirectory(old.id, creationID: old.creationID)
        try store.write(Data("old".utf8), to: oldLogs.appendingPathComponent("run.log"))
        let priorPath = store.logDirectory(old.id).appendingPathComponent("unowned.log")
        try store.write(Data("unowned".utf8), to: priorPath)
        expect(h.cli("--remove-task", old.id).code == 0, "remove while the scheduler is listening")
        expect(h.cli("--add-task", "-", stdin: #"{"id":"hello","name":"Recreated","executable":"/bin/echo","workingDirectory":"\#(work.path)","schedule":{"interval":{"minutes":5}}}"#).code == 0,
               "recreate the same ID before the app processes either notification")
        guard case .loaded(let recreatedConfig) = store.loadConfig(),
              let recreated = recreatedConfig.tasks.first(where: { $0.id == old.id }) else { Issue.record("recreated task loads"); return }
        let newLogs = store.logDirectory(recreated.id, creationID: recreated.creationID)
        let newLog = newLogs.appendingPathComponent("run.log")
        try store.write(Data("new".utf8), to: newLog)
        await scheduler.reloadFromDisk()
        let newFiles = try FileManager.default.contentsOfDirectory(atPath: newLogs.path)
        expect(oldLogs != newLogs && !FileManager.default.fileExists(atPath: oldLogs.path) && newFiles == ["run.log"]
               && FileManager.default.fileExists(atPath: priorPath.path), "cleanup touches only the old generation and unowned logs are not inherited")

        let olderLog = store.logDirectory(recreated.id).appendingPathComponent("recorded.log")
        try store.write(Data("recorded".utf8), to: olderLog)
        var matching = TaskRuntimeState(anchor: Date(), creationID: recreated.creationID)
        matching.append(RunRecord(id: "recorded", trigger: .manual, startedAt: Date(), duration: 0,
                                  status: .succeeded, logPath: olderLog.path))
        var migrationSnapshot = TaskStateFile(tasks: [recreated.id: matching])
        store.migrateGenerationLogs(for: old, state: &migrationSnapshot)
        expect(FileManager.default.fileExists(atPath: olderLog.path), "a mismatched generation cannot claim an ID-only log")
        store.migrateGenerationLogs(for: recreated, state: &migrationSnapshot)
        let moved = newLogs.appendingPathComponent("recorded.log")
        expect(migrationSnapshot.tasks[recreated.id]?.history.last?.logPath == moved.path
               && FileManager.default.fileExists(atPath: moved.path) && !FileManager.default.fileExists(atPath: olderLog.path),
               "a matching generation retains its recorded legacy log")

        var legacy = saved
        legacy.creationID = nil
        var migration = legacy
        migration.id = "legacy"
        var dot = legacy
        dot.id = "a.b"
        var underscore = legacy
        underscore.id = "a_b"
        expect(store.logDirectory(dot.id) != store.logDirectory(underscore.id), "legacy aliases have distinct log directories")
        let legacyLog = store.logsURL.appendingPathComponent("legacy/old.log")
        let sharedLog = store.logsURL.appendingPathComponent("a_b/shared.log")
        for log in [legacyLog, sharedLog] { try store.write(Data("old".utf8), to: log) }
        try store.save(TaskConfig(tasks: [migration, dot, underscore]))
        await scheduler.reloadFromDisk()
        let migrated = store.logDirectory(migration.id).appendingPathComponent("old.log")
        expect(FileManager.default.fileExists(atPath: migrated.path), "a unique legacy folder is migrated")
        try store.write(Data("other".utf8), to: store.logDirectory(underscore.id).appendingPathComponent("other.log"))
        try await scheduler.delete(dot)
        try await scheduler.delete(underscore)
        store.removeLogs("")
        expect(FileManager.default.fileExists(atPath: sharedLog.path) && FileManager.default.fileExists(atPath: migrated.path),
               "removing task ids cannot delete ambiguous or unrelated logs")

        var upper = legacy
        upper.id = "LegacyCase"
        var lower = legacy
        lower.id = upper.id.lowercased()
        let caseLog = store.logsURL.appendingPathComponent("LegacyCase/case.log")
        try store.write(Data("case".utf8), to: caseLog)
        try store.save(TaskConfig(tasks: [upper, lower]))
        await scheduler.reloadFromDisk()
        try await scheduler.delete(lower)
        try await scheduler.delete(upper)
        expect(FileManager.default.fileExists(atPath: caseLog.path), "deleting case aliases never reassigns a legacy shared folder")

        let mixedID = "mixed"
        let recorded = store.logsURL.appendingPathComponent("mixed/recorded.log")
        let newer = store.logDirectory(mixedID).appendingPathComponent("newer.log")
        for log in [recorded, newer] { try store.write(Data("log".utf8), to: log) }
        let now = Date()
        var runtime = TaskRuntimeState(anchor: now)
        runtime.append(RunRecord(id: "recorded", slot: nil, trigger: .manual, startedAt: now, duration: 0,
                                 status: .succeeded, logPath: recorded.path))
        var snapshot = TaskStateFile(tasks: [mixedID: runtime])
        store.migrateLogs(for: [mixedID], state: &snapshot)
        let migratedRecord = store.logDirectory(mixedID).appendingPathComponent("recorded.log")
        expect(snapshot.tasks[mixedID]?.history.last?.logPath == migratedRecord.path
               && FileManager.default.fileExists(atPath: migratedRecord.path) && FileManager.default.fileExists(atPath: newer.path),
               "recorded legacy logs migrate without replacing an existing new directory")

        var invalid = saved
        invalid.id = ""
        expect(invalid.validationErrors.contains { $0.contains("id") }, "empty ids are refused")
        try store.save(TaskConfig(tasks: [invalid]))
        guard case .broken = store.loadConfig() else { Issue.record("empty persisted id accepted"); return }
        invalid.id = saved.id
        invalid.schedule = .weekly(weekdays: [Int.max], hour: 0, minute: 0)
        try store.write(TaskStore.encoder.encode(TaskConfig(tasks: [invalid])), to: store.configURL)
        guard case .broken(let message, _) = store.loadConfig() else { Issue.record("invalid persisted schedule accepted"); return }
        expect(message.contains("invalid schedule"), "invalid persisted weekdays are reported as damage")
        invalid.schedule = saved.schedule
        invalid.workingDirectory += "\0ignored"
        try store.save(TaskConfig(tasks: [invalid]))
        guard case .broken(let nulMessage, _) = store.loadConfig() else { Issue.record("NUL persisted path accepted"); return }
        expect(nulMessage.contains("NUL"), "embedded NULs in persisted definitions are rejected")

        // A damaged file is never overwritten by the command line.
        try store.write(Data("{broken".utf8), to: store.configURL)
        let refused = h.cli("--add-task", "-", stdin: #"{"name":"x","executable":"/bin/echo","workingDirectory":"/tmp","schedule":{"daily":{"hour":1,"minute":0}}}"#)
        expect(refused.code == 1 && (try? String(contentsOf: store.configURL, encoding: .utf8)) == "{broken", "damaged config left intact")
        await scheduler.reloadFromDisk()
        expect(scheduler.configError != nil && scheduler.nextWake == nil, "the app stops scheduling when the file is damaged")
        let firstBackupPath = scheduler.configError?.backup
        expect(firstBackupPath != nil, "damage has a backup")
        let firstBackup = try #require(firstBackupPath)
        try store.write(Data("{different damage".utf8), to: store.configURL)
        guard case .broken(_, let secondBackup?) = store.loadConfig() else { Issue.record("second snapshot must be backed up"); return }
        try store.write(Data("{broken".utf8), to: store.configURL)
        guard case .broken(_, let repeatedBackup) = store.loadConfig() else { Issue.record("original is still broken"); return }
        let firstBytes = try Data(contentsOf: URL(fileURLWithPath: firstBackup))
        let secondBytes = try Data(contentsOf: URL(fileURLWithPath: secondBackup))
        expect(repeatedBackup == firstBackup && firstBackup != secondBackup && firstBytes == Data("{broken".utf8)
               && secondBytes == Data("{different damage".utf8), "each distinct damaged snapshot is backed up once, including rapid edits")
        func refuseReset(_ backup: String?, bytes: Data) throws {
            do {
                try store.resetBrokenConfig(backup: backup)
                Issue.record("unsafe reset succeeded")
            } catch {}
            try #require(chmod(store.configURL.path, 0o600) == 0, "restore readability")
            let kept = try Data(contentsOf: store.configURL)
            expect(kept == bytes, "reset must leave the current file intact")
        }
        try refuseReset(secondBackup, bytes: firstBytes)
        expect(chmod(store.configURL.path, 0) == 0, "make config unreadable")
        try refuseReset(firstBackup, bytes: firstBytes)
        try store.write(secondBytes, to: URL(fileURLWithPath: firstBackup))
        try refuseReset(firstBackup, bytes: firstBytes)
        guard case .broken(_, nil) = store.loadConfig() else { Issue.record("mismatched backup advertised"); return }
        let repaired = try TaskStore.encoder.encode(TaskConfig(tasks: [saved]))
        try store.write(repaired, to: store.configURL)
        try refuseReset(firstBackup, bytes: repaired)
    }

    /// TASK-R8-4: --list-tasks and --add-task show power, network and Keychain settings (references only);
    /// lastRun carries skippedCount and lastAttempt is the newest record that was not skipped.
    @Test func listShowsExecutionSettingsAndLastAttempt() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("processes-cli-list-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TaskStore(directory: directory)
        try store.prepareDirectory(directory)
        var task = TaskDefinition(id: "release", name: "Release", executable: "/usr/bin/true", workingDirectory: "/tmp",
                                  schedule: .interval(minutes: 60), creationID: UUID())
        task.keepAwake = true
        task.onlyOnACPower = true
        task.needsNetwork = true
        task.keychainEnvironment = ["GH_TOKEN": KeychainRef(service: "github", account: "me")]
        try store.save(TaskConfig(tasks: [task]))
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        var runtime = TaskRuntimeState(for: task, fallbackAnchor: base)
        runtime.append(RunRecord(id: "f1", trigger: .scheduled, startedAt: base, duration: 4, status: .failed, exitCode: 3, summary: "no tag"))
        runtime.append(RunRecord(id: "s1", trigger: .scheduled, startedAt: base.addingTimeInterval(3600), duration: 0, status: .skipped,
                                 summary: RunRecord.overlapSummary(count: 2), skippedCount: 2))
        try store.save(TaskStateFile(tasks: [task.id: runtime]))
        let harness = CLIHarness(store: store)
        harness.running = false
        let listed = harness.cli("--list-tasks")
        let entry = try #require((try JSONSerialization.jsonObject(with: Data(listed.output.utf8)) as? [[String: Any]])?.first, "\(listed)")
        expect(entry["keepAwake"] as? Bool == true && entry["onlyOnACPower"] as? Bool == true && entry["needsNetwork"] as? Bool == true,
               "power and network settings are listed: \(listed.output)")
        expect((entry["keychainEnvironment"] as? [String: [String: String]]) == ["GH_TOKEN": ["service": "github", "account": "me"]],
               "Keychain references are listed: \(listed.output)")
        let lastRun = entry["lastRun"] as? [String: Any]
        let lastAttempt = entry["lastAttempt"] as? [String: Any]
        expect(lastRun?["status"] as? String == "skipped" && lastRun?["skippedCount"] as? Int == 2, "lastRun is the newest record with its count: \(String(describing: lastRun))")
        expect(lastAttempt?["status"] as? String == "failed" && lastAttempt?["exitCode"] as? Int == 3 && lastAttempt?["summary"] as? String == "no tag",
               "lastAttempt skips the skip: \(String(describing: lastAttempt))")

        let added = harness.cli("--add-task", "-", stdin: #"{"id":"plain","name":"Plain","executable":"/bin/echo","workingDirectory":"/tmp","schedule":{"interval":{"minutes":60}},"keychainEnvironment":{"API_TOKEN":{"service":"svc","account":"bot"}},"keepAwake":true}"#)
        expect(added.code == 0 && added.output.contains(#""keepAwake" : true"#) && added.output.contains(#""onlyOnACPower" : false"#)
               && added.output.contains(#""service" : "svc""#) && added.output.contains(#""account" : "bot""#),
               "--add-task prints the saved settings, Keychain as references: \(added.output)")
        expect(TaskCLI.guide.contains("lastAttempt") && TaskCLI.guide.contains("keychainEnvironment (service/account references"),
               "--tasks-help documents the new fields")
    }
}

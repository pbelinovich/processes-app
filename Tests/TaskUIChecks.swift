import AppKit

// Offscreen renders of the Tasks tab and the editor in light and dark themes, plus grid and interaction checks.
// Uses a fixture scheduler that never launches anything. No window is shown and focus never changes.

@main
enum TaskUIChecks {
    private actor HeldNetwork: NetworkWaiter {
        private var continuation: CheckedContinuation<Bool, Never>?
        var isWaiting: Bool { continuation != nil }

        func waitForNetwork(timeout: TimeInterval) async -> Bool {
            await withCheckedContinuation { continuation = $0 }
        }

        func release() {
            let pending = continuation
            continuation = nil
            pending?.resume(returning: true)
        }
    }

    private final class RecordingRunLauncher: TaskLauncher, @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [LaunchRequest] = []
        var requests: [LaunchRequest] { lock.withLock { recorded } }

        func launch(_ request: LaunchRequest) throws -> any RunningTask {
            lock.withLock { recorded.append(request) }
            throw LaunchFailure(message: "The UI fixture never launches a subprocess.")
        }

        func adopt(pid: pid_t, seconds: UInt64, microseconds: UInt64, timeout: TimeInterval, logURL: URL?, marker: String?) -> (any RunningTask)? {
            nil
        }
    }

    private actor HeldPreviewLookups {
        private(set) var lookups: [TaskPreviewResolver.Lookup] = []
        private var pending: [String: CheckedContinuation<TaskPreviewResolver.Executable, Never>] = [:]

        func resolve(_ lookup: TaskPreviewResolver.Lookup) async -> TaskPreviewResolver.Executable {
            lookups.append(lookup)
            return await withCheckedContinuation { pending[lookup.executable] = $0 }
        }

        func complete(_ executable: String, at path: String) {
            pending.removeValue(forKey: executable)!.resume(returning: .init(path: path, isExecutable: true))
        }
    }

    @MainActor
    private static func waitUntil(attempts: Int = 200, _ condition: () async -> Bool) async throws {
        for _ in 0..<attempts {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        preconditionFailure("Timed out waiting for the task UI")
    }

    @MainActor
    private static func checkPreviewResolution() async throws {
        let lookups = HeldPreviewLookups()
        let pool = TaskPreviewLookupPool { await lookups.resolve($0) }
        let resolver = TaskPreviewResolver(pool: pool)
        var first = TaskDefinition(name: "Preview", executable: "obsolete", workingDirectory: "/tmp", schedule: .daily(hour: 12, minute: 0))
        first.path = "/old"
        var second = first
        second.executable = "current"
        second.environment["PATH"] = "/updated"
        var updates = 0
        precondition(resolver.command(for: first) { preconditionFailure("An obsolete lookup published") } == nil)
        try await waitUntil { await lookups.lookups.count == 1 }
        precondition(resolver.command(for: second) { updates += 1 } == nil)
        try await waitUntil { await lookups.lookups.count == 2 }
        await lookups.complete("current", at: "/updated/current")
        try await waitUntil { updates == 1 }
        await lookups.complete("obsolete", at: "/old/obsolete")
        second.arguments = ["new argument"]
        second.timeoutMinutes = 90
        let cached = resolver.command(for: second) { preconditionFailure("Reused lookup must not publish again") }
        precondition(cached?.argv == ["/updated/current", "new argument"], "Arguments and unrelated edits reuse the executable lookup")
        let paths = await lookups.lookups.map(\.path)
        precondition(paths == ["/old", "/updated"], "A current lookup can finish while the obsolete lookup is still blocked")
    }

    @MainActor
    private static func checkLocalPreviewWithBlockedLookups() async throws {
        let lookups = HeldPreviewLookups()
        let pool = TaskPreviewLookupPool { await lookups.resolve($0) }
        let rowResolver = TaskPreviewResolver(pool: pool)
        let task = TaskDefinition(name: "Network preview", executable: "blocked-row", workingDirectory: "/tmp", schedule: .daily(hour: 12, minute: 0))
        precondition(rowResolver.command(for: task) {} == nil)
        try await waitUntil { await lookups.lookups.count == 1 }

        var draft = task
        draft.executable = "blocked-editor"
        let editor = TaskEditorController(task: draft, previewResolver: TaskPreviewResolver(pool: pool))
        _ = editor.view
        try await waitUntil { await lookups.lookups.count == 2 }
        editor.executable.stringValue = "never-probed"
        editor.changed()
        editor.executable.stringValue = "/usr/bin/true"
        editor.changed()
        var saved: TaskDefinition?
        editor.onSave = { value, _ in saved = value }
        precondition(editor.preview.string.contains("[0] /usr/bin/true"),
                     "An absolute path can be previewed with both shared workers blocked")
        editor.saveTask()
        try await waitUntil { saved?.executable == "/usr/bin/true" && editor.canDismiss }
        let held = await lookups.lookups.map(\.executable)
        precondition(held == ["blocked-row", "blocked-editor"], "Only two executable probes are active across the row and editor")

        await lookups.complete("blocked-editor", at: "/obsolete/blocked-editor")
        try await waitUntil { await lookups.lookups.count == 3 }
        let completed = await lookups.lookups.map(\.executable)
        precondition(completed.last == "/usr/bin/true" && editor.preview.string.contains("[0] /usr/bin/true"),
                     "Only the newest queued lookup starts, and an obsolete result cannot replace the saved preview")
        await lookups.complete("/usr/bin/true", at: "/usr/bin/true")
        await lookups.complete("blocked-row", at: "/obsolete/blocked-row")
        print("PASS: a local absolute command previews and saves with both probe slots blocked")
    }

    @MainActor
    private static func checkPendingSave() async throws {
        let task = TaskDefinition(name: "Fixture", mode: .shell, script: "echo fixture",
                                  workingDirectory: "/tmp", schedule: .daily(hour: 12, minute: 0))
        let host = TaskEditorWindow()
        let editor = TaskEditorController(task: task)
        let window = host.replace(with: editor)!
        let replacement = TaskEditorController(task: task)
        let actions = editor.view.subviews.compactMap { $0 as? NSStackView }.first!
        let cancel = actions.arrangedSubviews.compactMap { $0 as? NSButton }.first!
        let save = actions.arrangedSubviews.compactMap { $0 as? NSButton }.last!
        func pickers(in view: NSView) -> [NSButton] {
            if let button = view as? NSButton, button.title == "Choose…" { return [button] }
            return view.subviews.flatMap { pickers(in: $0) }
        }
        let chooserButtons = pickers(in: editor.view)

        var submitted: [TaskDefinition] = []
        var completion: CheckedContinuation<Void, any Error>?
        editor.onSave = { value, _ in
            submitted.append(value)
            try await withCheckedThrowingContinuation { completion = $0 }
        }
        precondition(window.makeFirstResponder(editor.name))
        let fieldEditor = editor.name.currentEditor() as! NSTextView
        fieldEditor.string = "Committed field editor value"
        editor.saveTask()
        editor.saveTask()
        try await waitUntil { completion != nil }
        precondition(submitted.count == 1 && submitted[0].name == "Committed field editor value",
                     "Save commits active field editing before capturing the form")
        precondition(editor.name.currentEditor() == nil && !editor.name.isEnabled && !editor.timeout.isEnabled
                     && !editor.mode.isEnabled && !editor.kind.isEnabled && !editor.network.isEnabled
                     && editor.weekdays.allSatisfy { !$0.isEnabled } && !editor.script.isEditable
                     && !editor.arguments.isEditable && !editor.environment.isEditable
                     && chooserButtons.count == 2 && chooserButtons.allSatisfy { !$0.isEnabled },
                     "The entire form and both pickers are frozen while the transaction is pending")
        precondition(!cancel.isEnabled && !save.isEnabled && save.title == "Saving…"
                     && !host.windowShouldClose(window) && host.replace(with: replacement) == nil,
                     "Cancel, title-bar close and replacing the current editor are blocked while saving")

        completion?.resume(throwing: TaskScheduler.EditError.unavailable)
        completion = nil
        try await waitUntil { editor.canDismiss }
        precondition(host.windowShouldClose(window) && editor.name.isEnabled && editor.kind.isEnabled && editor.script.isEditable
                     && chooserButtons.allSatisfy(\.isEnabled) && cancel.isEnabled && save.isEnabled
                     && !editor.limit.isEnabled && editor.errors.stringValue == TaskScheduler.EditError.unavailable.localizedDescription,
                     "A failed Save unfreezes the editor and shows its error without enabling an inactive catch-up limit")

        editor.saveTask()
        try await waitUntil { completion != nil }
        completion?.resume()
        completion = nil
        try await waitUntil { editor.canDismiss }
        precondition(submitted.count == 2 && host.replace(with: replacement) != nil,
                     "A committed Save closes and another editor can replace it")
        print("PASS: a pending save commits first responder input and blocks edits, dismissal and replacement")
    }

    @MainActor
    private static func checkLogRecovery(in root: URL) async throws {
        for reopen in [false, true] {
            let list = ProcessListController(captureSnapshot: { _ in .empty },
                sampleSystem: { .init(cpuPercent: nil, memoryBytes: nil, freeDiskBytes: nil, uptime: 0) })
            let scheduler = try await UITaskFixtures.scheduler(in: root.appendingPathComponent(reopen ? "reopen" : "refresh"))
            list.scheduler = scheduler
            let path = scheduler.runtime("report")!.history.last!.logPath!
            let log = URL(fileURLWithPath: path)
            let temporarilyMoved = log.appendingPathExtension("held")
            try FileManager.default.moveItem(at: log, to: temporarilyMoved)
            list.selectTab(ProcessListController.tasksTab)
            list.showCachedRows()
            defer { list.stopUpdating() }
            list.toggleTask("report")
            await list.waitForTaskLogPreview()

            let detailIndex = list.rows.firstIndex { if case .taskDetails = $0 { return true }; return false }!
            func logState() -> (available: Bool, tail: [String], controlsEnabled: Bool) {
                guard case .taskDetails(let model, _) = list.rows[detailIndex] else { fatalError() }
                let cell = list.tableView(list.table, viewFor: nil, row: detailIndex) as! TaskDetailsCell
                let controls = cell.subviews.compactMap { $0 as? NSButton }.filter {
                    $0.title == "Open log" || $0.title == "Show in Finder"
                }
                precondition(controls.count == 2 && controls.allSatisfy { $0.isEnabled == model.logAvailable })
                return (model.logAvailable, model.tail, controls.allSatisfy(\.isEnabled))
            }
            precondition(!logState().available && logState().tail.isEmpty && !logState().controlsEnabled)
            try FileManager.default.moveItem(at: temporarilyMoved, to: log)
            list.tasksDidChange()
            await list.waitForTaskLogPreview()
            precondition(!logState().available, "Ordinary row changes retain an unavailable preview")

            func revalidate() async {
                if reopen {
                    list.stopUpdating()
                    list.showCachedRows()
                } else {
                    list.refreshNow()
                }
                await list.waitForTaskLogPreview()
            }
            await revalidate()
            let recovered = logState()
            precondition(recovered.available && !recovered.tail.isEmpty && recovered.controlsEnabled,
                         "Refresh and reopening independently retry unavailable logs for the same run")
            try FileManager.default.moveItem(at: log, to: temporarilyMoved)
            list.tasksDidChange()
            precondition(logState().available, "An ordinary row refresh uses cached availability")
            await revalidate()
            let removed = logState()
            precondition(!removed.available && !removed.controlsEnabled && removed.tail == recovered.tail,
                         "Revalidating a removed log disables both actions and retains its completed tail")

            try Data("different fixture output\n".utf8).write(to: log)
            await revalidate()
            let restored = logState()
            precondition(restored.available && restored.controlsEnabled && restored.tail == recovered.tail,
                         "When the file returns, both actions recover and the original tail remains cached")
        }
        print("PASS: Refresh and reopen detect log removal and restoration, preserving completed tails")
    }

    @MainActor
    private static func checkRunButtonExpectation(in directory: URL) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = TaskStore(directory: directory)
        let launcher = RecordingRunLauncher()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let scheduler = TaskScheduler(store: store, launcher: launcher, network: FixtureNetwork(), now: { now })
        await scheduler.start()
        var task = TaskDefinition(name: "Run preview", executable: "/bin/echo", arguments: ["shown"],
                                  workingDirectory: directory.path, schedule: .interval(minutes: 60))
        task.id = "clicked"
        task.environment["FIXTURE_MODE"] = "\u{00E9}"
        try await scheduler.add(task)

        let list = ProcessListController()
        list.scheduler = scheduler
        list.selectTab(ProcessListController.tasksTab)
        list.showCachedRows()
        defer { list.stopUpdating() }
        list.toggleTask(task.id)
        func runButton(in cell: TaskDetailsCell) -> NSButton {
            cell.subviews.compactMap { $0 as? NSButton }.first { $0.title == "Run now" }!
        }
        func shownCell() -> TaskDetailsCell {
            let row = list.rows.firstIndex { if case .taskDetails = $0 { return true }; return false }!
            return list.tableView(list.table, viewFor: nil, row: row) as! TaskDetailsCell
        }
        func footerShows(_ error: TaskScheduler.EditError) -> Bool {
            list.view.subviews.compactMap { $0 as? NSTextField }.contains { $0.stringValue == error.localizedDescription }
        }

        let unresolved = TaskRowModel(scheduler.tasks[0], scheduler: scheduler, expanded: true, dateContext: .init())
        precondition(!runButton(in: TaskDetailsCell(model: unresolved, fullHistory: false)).isEnabled,
                     "Run now is unavailable until an exact command is displayed")
        let staleCommand = shownCell()
        let originalGeneration = scheduler.tasks[0].creationID
        precondition(staleCommand.subviews.compactMap { $0 as? NSTextField }.contains { $0.stringValue == "/bin/echo shown" })
        let edit = TaskCLI.run(["ProcessesMenu", "--update-task", "-"], environment: .init(
            store: store, readInput: { _ in Data(#"{"id":"clicked","arguments":["edited"]}"#.utf8) }))
        precondition(edit.code == 0)
        runButton(in: staleCommand).performClick(nil)
        try await waitUntil { footerShows(.runPreviewChanged) }
        precondition(launcher.requests.isEmpty && scheduler.tasks[0].creationID == originalGeneration,
                     "The actual button refuses a newer command from the same task generation")
        let staleEncoding = shownCell()
        precondition(staleEncoding.subviews.compactMap { $0 as? NSTextField }.contains { $0.stringValue == "/bin/echo edited" },
                     "The row refreshes to show the committed new argv")

        let encoded = TaskCLI.run(["ProcessesMenu", "--update-task", "-"], environment: .init(
            store: store, readInput: { _ in Data(#"{"id":"clicked","environment":{"FIXTURE_MODE":"e\u0301"}}"#.utf8) }))
        precondition(encoded.code == 0)
        runButton(in: staleEncoding).performClick(nil)
        try await waitUntil {
            footerShows(.runPreviewChanged) && scheduler.tasks[0].environment["FIXTURE_MODE"]?.hasSameUTF8(as: "e\u{0301}") == true
        }
        precondition(launcher.requests.isEmpty, "The actual button rejects an encoding-only CLI edit without an unrelated name edit")
        let staleGeneration = shownCell()

        _ = try store.modify(now: { now }) { $0.tasks.removeAll() }
        task.arguments = ["edited"]
        task.environment["FIXTURE_MODE"] = "e\u{0301}"
        let replacement = try store.modify(now: { now }) { $0.tasks.append(task) }.tasks[0]
        runButton(in: staleGeneration).performClick(nil)
        try await waitUntil { footerShows(.staleTask) }
        precondition(launcher.requests.isEmpty && replacement.creationID != originalGeneration,
                     "The clicked cell cannot run a replacement with identical displayed argv")

        runButton(in: shownCell()).performClick(nil)
        try await waitUntil { launcher.requests.count == 1 && !footerShows(.staleTask) }
        await scheduler.waitUntilIdle()
        precondition(launcher.requests[0].argv == ["/bin/echo", "edited"] &&
                     launcher.requests[0].environment["FIXTURE_MODE"]?.hasSameUTF8(as: "e\u{0301}") == true,
                     "A new click authorizes the refreshed command and environment bytes")
        print("PASS: the Run now button rejects stale command, environment bytes and generation, then accepts the refreshed row")
    }

    @MainActor
    private static func checkSaveAndRun(in directory: URL) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let launcher = RecordingRunLauncher()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let scheduler = TaskScheduler(store: TaskStore(directory: directory), launcher: launcher, network: FixtureNetwork(), now: { now })
        await scheduler.start()
        let list = ProcessListController()
        list.scheduler = scheduler
        list.selectTab(ProcessListController.tasksTab)
        list.showCachedRows()
        defer { list.stopUpdating() }

        let editor = TaskEditorController(task: nil, defaultFolder: directory.path)
        _ = editor.view
        var closed = false
        editor.onClose = { closed = true }
        editor.onSave = { value, original in
            if let original { try await scheduler.update(value, original: original) } else { try await scheduler.add(value) }
        }
        editor.onRunAfterSave = { list.runSavedTask($0, argv: $1) }
        editor.name.stringValue = "Save and run"
        editor.executable.stringValue = "/bin/echo"
        editor.arguments.string = "saved"
        editor.changed()
        precondition(editor.saveAndRunButton.isEnabled && editor.preview.string.contains("[1] saved"))
        editor.saveAndRun()
        try await waitUntil { closed && launcher.requests.count == 1 }
        await scheduler.waitUntilIdle()
        precondition(launcher.requests[0].argv == ["/bin/echo", "saved"] && scheduler.tasks.count == 1,
                     "Save and Run adds the task, then runs the previewed argv once")

        var changed = scheduler.tasks[0]
        changed.arguments = ["not saved"]
        list.runSavedTask(changed, argv: ["/bin/echo", "not saved"])
        precondition(launcher.requests.count == 1 && list.view.subviews.compactMap { $0 as? NSTextField }
            .contains { $0.stringValue == TaskScheduler.EditError.runPreviewChanged.localizedDescription },
                     "Save and Run refuses an argv that differs from the saved task")
        print("PASS: Save and Run saves first, then runs the shown command through the checked Run now path")
    }

    @MainActor
    private static func checkFormatsAndTilde() async throws {
        precondition(TaskFormat.duration(41) == "41 s" && TaskFormat.duration(65) == "1 min 05 s"
                     && TaskFormat.duration(3720) == "1 h 02 min", "durations carry units")
        precondition(TaskFormat.schedule(.interval(minutes: 1440)) == "Every 24 h" && TaskFormat.schedule(.interval(minutes: 2880)) == "Every 2 days"
                     && TaskFormat.schedule(.daily(hour: 9, minute: 0)) == "Daily at 09:00", "interval schedules never read as daily")
        let context = TaskRowModel.DateContext()
        let date = Date()
        precondition(TaskFormat.when(date, in: context) == TaskFormat.when(date, in: context))

        let home = NSHomeDirectory()
        let task = TaskDefinition(name: "Backup", executable: "/usr/bin/rsync", arguments: ["-a", "~/Pictures/", "/Volumes/B/"],
                                  workingDirectory: "/tmp", schedule: .daily(hour: 9, minute: 0))
        let editor = TaskEditorController(task: task)
        _ = editor.view
        try await waitUntil { editor.preview.string.contains("[0] /usr/bin/rsync") }
        precondition(!editor.tildeWarning.isHiddenOrHasHiddenAncestor
                     && editor.tildeWarning.stringValue == "~ is not expanded without a shell: rsync gets a literal ~/Pictures/."
                     && editor.preview.string.contains("[2] ~/Pictures/"), "a literal ~ argument is warned about, and previewed as is: \(editor.tildeWarning.isHiddenOrHasHiddenAncestor) \(editor.tildeWarning.stringValue) \(editor.preview.string)")
        editor.mode.selectedSegment = 1
        editor.changed()
        precondition(editor.tildeWarning.isHiddenOrHasHiddenAncestor, "shell mode expands ~ itself")
        editor.mode.selectedSegment = 0
        editor.changed()
        editor.expandTilde.performClick(nil)
        precondition(editor.current().arguments == ["-a", home + "/Pictures/", "/Volumes/B/"]
                     && editor.tildeWarning.isHiddenOrHasHiddenAncestor
                     && editor.preview.string.contains("[2] \(home)/Pictures/"), "Expand ~ rewrites only leading ~ and the preview follows")
        print("PASS: durations and schedules carry units; a literal ~ argument is warned about and can be expanded")
    }

    @MainActor
    private static func checkCLIRunFeedback() {
        let list = ProcessListController(captureSnapshot: { _ in .empty },
            sampleSystem: { .init(cpuPercent: nil, memoryBytes: nil, freeDiskBytes: nil, uptime: 0) })
        list.receive(.empty)
        list.selectTab(ProcessListController.tasksTab)
        list.showCachedRows()
        defer { list.stopUpdating() }

        func footerContains(_ snippet: String) -> Bool {
            list.view.subviews.compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains(snippet) }
        }
        func report(_ taskID: String, rejection: String? = nil) {
            let token = list.beginCLIRunRequest(for: taskID)
            list.finishCLIRunRequest(for: taskID, token: token, rejection: rejection)
        }
        report("first", rejection: "Original rejection")
        report("second", rejection: "Latest rejection")
        precondition(footerContains("“second”. Latest rejection"), "The latest failed CLI submission identifies its task")
        report("unrelated")
        precondition(footerContains("Latest rejection"), "An unrelated success does not clear the currently displayed rejection")
        report("second")
        precondition(footerContains("Original rejection") && !footerContains("Latest rejection"),
                     "Success clears only the matching task's rejection and reveals the other unresolved task")

        for tab in [0, 1] {
            list.selectTab(tab)
            precondition(!footerContains("CLI run rejected"), "Process tabs never show task CLI feedback")
        }
        list.selectTab(ProcessListController.tasksTab)
        list.refreshNow()
        precondition(footerContains("Original rejection"), "A refresh retains feedback for the unresolved task")

        let older = list.beginCLIRunRequest(for: "first")
        report("first")
        list.finishCLIRunRequest(for: "first", token: older, rejection: "Late rejection")
        precondition(!footerContains("CLI run rejected") && footerContains("Tasks"),
                     "Successful submission clears its error and an older response cannot restore it")
        print("PASS: CLI feedback is scoped to Tasks and successful submissions clear only matching errors")
    }

    @MainActor
    private static func checkTaskDateRefresh(in directory: URL) async throws {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let fixtureNow = utc.date(from: DateComponents(year: 2027, month: 1, day: 6, hour: 13))!
        var displayNow = fixtureNow
        let sleep = SleepControl(run: { _, _ in .init(status: 0, output: "") })
        let list = ProcessListController(captureSnapshot: { _ in .empty }, sleepControl: sleep,
            sampleSystem: { .init(cpuPercent: nil, memoryBytes: nil, freeDiskBytes: nil, uptime: 0) },
            taskDateContext: { .init(now: displayNow, calendar: utc) })
        list.scheduler = try await UITaskFixtures.scheduler(in: directory, now: fixtureNow, calendar: utc)
        list.selectTab(ProcessListController.tasksTab)
        list.startUpdating()
        defer { list.stopUpdating() }

        func reportTitle() -> String {
            let index = list.rows.firstIndex {
                if case .task(let model, _) = $0 { return model.task.id == "report" }
                return false
            }!
            return (list.tableView(list.table, viewFor: nil, row: index) as! TaskCell).titleLabel.stringValue
        }

        precondition(reportTitle().contains("next tomorrow "), "The next run begins on the following calendar day")
        displayNow = utc.startOfDay(for: utc.date(byAdding: .day, value: 1, to: fixtureNow)!)
        try await waitUntil(attempts: 500) { !reportTitle().contains("next tomorrow ") }
        displayNow = fixtureNow
        list.refreshNow()
        precondition(reportTitle().contains("next tomorrow "), "Explicit Refresh updates Tasks date labels synchronously")
        print("PASS: a visible Tasks tab refreshes relative dates at rollover and on Refresh")
    }

    /// TASK-R7-7/8: "On the clock" and retries in the editor, row title, details and history.
    @MainActor
    private static func checkClockAndRetry(in directory: URL) async throws {
        precondition(TaskFormat.schedule(.interval(minutes: 15, alignToClock: true)) == "Every 15 min (on the clock)"
                     && TaskFormat.schedule(.interval(minutes: 1440, alignToClock: true)) == "Every 24 h (on the clock)",
                     "aligned intervals say so, consistent with the Every 24 h override")
        let editor = TaskEditorController(task: TaskDefinition(name: "Aligned", executable: "/bin/echo", workingDirectory: "/tmp",
                                                                schedule: .interval(minutes: 15, alignToClock: true)))
        _ = editor.view
        precondition(editor.onClock.state == .on && editor.onClock.isEnabled && editor.current().schedule == .interval(minutes: 15, alignToClock: true),
                     "the editor loads an aligned interval")
        editor.every.stringValue = "7"
        editor.changed()
        precondition(!editor.onClock.isEnabled && editor.onClock.toolTip == TaskSchedule.alignmentProblem
                     && editor.current().schedule == .interval(minutes: 7), "an interval that does not divide 24 h disables the checkbox and explains why")
        editor.every.stringValue = "2"
        editor.unit.selectItem(at: 1)
        editor.changed()
        precondition(editor.onClock.isEnabled && editor.current().schedule == .interval(minutes: 120, alignToClock: true), "2 h can be aligned")
        precondition(editor.current().retry == nil && !editor.retryCount.isEnabled, "no retry by default; its fields are disabled")
        editor.retryEnabled.state = .on
        editor.changed()
        precondition(editor.retryCount.isEnabled && editor.current().retry == TaskRetryPolicy(count: 3, delayMinutes: 5), "retry defaults: 3 × 5 min")
        editor.retryCount.stringValue = "9"
        editor.changed()
        precondition(editor.current().validationErrors(checkWorkingDirectory: false) == [TaskRetryPolicy.rangeProblem], "retry count is limited")

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        // The fixture launcher always fails to start, which earns a retry.
        let scheduler = TaskScheduler(store: TaskStore(directory: directory), launcher: RecordingRunLauncher(), network: FixtureNetwork(), now: { now })
        await scheduler.start()
        var task = TaskDefinition(name: "Retrying", executable: "/bin/echo", workingDirectory: directory.path,
                                  schedule: .interval(minutes: 60, alignToClock: true))
        task.retry = TaskRetryPolicy(count: 2, delayMinutes: 5)
        try await scheduler.add(task)
        try await scheduler.runNow(task.id)
        await scheduler.waitUntilIdle()
        let context = TaskRowModel.DateContext(now: now)
        let model = TaskRowModel(scheduler.tasks[0], scheduler: scheduler, expanded: true, dateContext: context)
        let retryTime = TaskFormat.when(now.addingTimeInterval(300), in: context)
        precondition(model.soonerRetry?.attempt == RetryAttempt(number: 1, total: 2), "the row knows the pending retry")
        precondition(TaskCell.title(model).string.contains(" · retry at \(retryTime)"), "the row shows the retry time: \(TaskCell.title(model).string)")
        let fields = TaskDetailsCell.fieldValues(model)
        precondition(fields.contains { $0.title == "Schedule" && $0.value.contains("Every hour (on the clock)") && $0.value.contains("retry 2× / 5 min") },
                     "the Schedule line mentions on the clock and the retry policy")
        precondition(fields.contains { $0.title == "Next run" && $0.value.hasPrefix("retry 1/2 at \(retryTime) · then ") }, "Next run shows the retry first")
        var record = scheduler.runtime(task.id)!.history.last!
        record.trigger = .retry
        record.retry = RetryAttempt(number: 1, total: 2)
        precondition(TaskHistoryRow(record, dates: context).labels[4].stringValue == "retry 1/2", "history shows retry n/N")
        print("PASS: On the clock and retry controls in the editor; retry time in the row, details and history")
    }

    @MainActor
    static func main() async throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        try await checkPreviewResolution()
        try await checkLocalPreviewWithBlockedLookups()
        try await checkPendingSave()
        try await checkFormatsAndTilde()
        let output = ProcessInfo.processInfo.environment["PROCESSES_SCREENSHOT_DIR"] ?? "/tmp/processes-ui-04"
        try FileManager.default.createDirectory(atPath: output, withIntermediateDirectories: true)
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("processes-task-ui-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try await checkLogRecovery(in: root.appendingPathComponent("log-recovery"))
        try await checkRunButtonExpectation(in: root.appendingPathComponent("clicked-run"))
        try await checkClockAndRetry(in: root.appendingPathComponent("clock-retry"))
        checkCLIRunFeedback()
        try await checkSaveAndRun(in: root.appendingPathComponent("save-and-run"))
        try await checkTaskDateRefresh(in: root.appendingPathComponent("date-refresh"))

        func cache(_ view: NSView, name: String) throws {
            guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { fatalError("No bitmap") }
            view.appearance?.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: bitmap) }
            try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: output).appendingPathComponent(name + ".png"))
            print("PASS: offscreen \(name) → \(output)/\(name).png")
        }

        var index = 0
        func controller(dark: Bool, login: Bool = true, network: any NetworkWaiter = FixtureNetwork()) async throws -> (ProcessListController, NSWindow) {
            index += 1
            let controller = ProcessListController()
            controller.scheduler = try await UITaskFixtures.scheduler(in: root.appendingPathComponent("store-\(index)"), network: network)
            controller.loginItemEnabled = { login }
            let window = NSWindow(contentViewController: controller)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            controller.view.appearance = window.appearance
            controller.systemSummary.update(SystemInformation(cpuPercent: 23, memoryBytes: 10_737_418_240, freeDiskBytes: 137_438_953_472, uptime: 98_040))
            controller.selectTab(ProcessListController.tasksTab)
            controller.showCachedRows()
            return (controller, window)
        }
        func layout(_ controller: ProcessListController, _ window: NSWindow) {
            window.setContentSize(controller.preferredContentSize)
            controller.view.layoutSubtreeIfNeeded()
            controller.table.layoutSubtreeIfNeeded()
            controller.view.displayIfNeeded()
        }
        func taskRow(_ controller: ProcessListController, _ id: String) -> Int {
            controller.rows.firstIndex { if case .task(let model, _) = $0 { return model.task.id == id }; return false }!
        }

        for dark in [true, false] {
            let (list, window) = try await controller(dark: dark)
            await Task.yield()
            layout(list, window)
            try cache(list.view, name: dark ? "tasks-dark" : "tasks-light")
            // Grid: chevron 12, dot 28, title 42, switch at trailing − 12.
            for row in list.rows.indices {
                guard let cell = list.table.view(atColumn: 0, row: row, makeIfNecessary: true) as? TaskCell else { continue }
                cell.layoutSubtreeIfNeeded()
                precondition(abs(cell.convert(cell.chevron.frame, to: list.view).minX - 12) < 0.1, "task chevron on the 12 pt line")
                precondition(abs(cell.convert(cell.titleLabel.frame, to: list.view).minX - 42) < 0.1, "task title on the 42 pt line")
                precondition(abs(cell.convert(cell.toggle.frame, to: list.view).maxX - 548) < 0.5, "switch ends at trailing − 12")
                precondition(cell.statusLabel.frame.maxX <= cell.toggle.frame.minX - 8 + 0.1 && cell.titleLabel.frame.maxX <= cell.statusLabel.frame.minX - 8 + 0.1,
                             "title, status and switch never overlap")
            }
            // A long title stays on one line: next run first, schedule truncated with an ellipsis.
            let backupCell = list.table.view(atColumn: 0, row: taskRow(list, "backup"), makeIfNecessary: true) as! TaskCell
            backupCell.layoutSubtreeIfNeeded()
            let title = backupCell.titleLabel
            let style = title.attributedStringValue.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
            let shown = title.stringValue
            let prefix = NSAttributedString(attributedString: title.attributedStringValue.attributedSubstring(
                from: NSRange(location: 0, length: (shown as NSString).range(of: " · Mon").location)))
            precondition(style?.lineBreakMode == .byTruncatingTail && title.cell?.wraps == false && title.maximumNumberOfLines == 1
                         && shown.hasPrefix("Backup photos · next ") && shown.hasSuffix("Mon, Wed, Fri at 09:30")
                         && title.attributedStringValue.size().width > title.frame.width
                         && prefix.size().width < title.frame.width
                         && title.cell!.cellSize(forBounds: NSRect(x: 0, y: 0, width: title.frame.width, height: 1000)).height < 20,
                         "the row title is one truncated line that keeps the next run visible: \(shown)")
            precondition(backupCell.statusIcon.image != nil && backupCell.statusIcon.accessibilityLabel() == "Failed: exit 23",
                         "status has a symbol and an accessibility label, not only a color")
            withExtendedLifetime(window) {}
            // A fresh controller: resizing an already laid-out offscreen window does not move the header.
            let (expanded, expandedWindow) = try await controller(dark: dark)
            expanded.toggleTask("report")
            try await waitUntil {
                expanded.rows.contains { if case .taskDetails(let model, _) = $0 { return model.commandText.hasPrefix("/opt/homebrew/bin/gh") }; return false }
            }
            layout(expanded, expandedWindow)
            try cache(expanded.view, name: dark ? "task-expanded-dark" : "task-expanded-light")
            withExtendedLifetime(expandedWindow) {}
        }

        // Interactions and states.
        let network = HeldNetwork()
        let (list, window) = try await controller(dark: true, login: false, network: network)
        let storeDirectory = root.appendingPathComponent("store-\(index)")
        layout(list, window)
        precondition(list.openAtLogin.state == .off && list.openAtLogin.title == "Open at login", "login checkbox reflects the system state")
        precondition(!list.openAtLogin.frame.intersects(list.preventSleep.frame) && list.view.bounds.contains(list.openAtLogin.frame)
                     && abs(list.openAtLogin.frame.maxX - 548) < 1, "login checkbox sits right of the sleep checkbox without overlap")
        var requested: Bool?
        list.onSetLoginItem = { requested = $0 }
        list.openAtLogin.performClick(nil)
        precondition(requested == true, "clicking the checkbox asks to open at login")
        guard let scheduler = list.scheduler else { fatalError() }
        let scheduledTask = scheduler.tasks.first { $0.id == "report" }!
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let today = TaskRowModel.DateContext(now: date, calendar: calendar)
        let tomorrow = TaskRowModel.DateContext(now: date.addingTimeInterval(86_400), calendar: calendar)
        calendar.timeZone = TimeZone(secondsFromGMT: 3 * 3600)!
        let newZone = TaskRowModel.DateContext(now: date, calendar: calendar)
        func scheduledRow(_ context: TaskRowModel.DateContext) -> ProcessRow {
            .task(TaskRowModel(scheduledTask, scheduler: scheduler, expanded: false, dateContext: context), false)
        }
        let initialRow = scheduledRow(today)
        precondition(initialRow.hasSameContent(as: scheduledRow(today)))
        precondition(!initialRow.hasSameContent(as: scheduledRow(tomorrow)) && !initialRow.hasSameContent(as: scheduledRow(newZone)),
                     "The same scheduled instant can need a different label after a day or time-zone change")
        precondition(list.rows.contains { if case .notice(let text, _, _) = $0 { return text.contains("login") }; return false },
                     "a notice explains that missed tasks need the app to open at login")
        precondition(list.rows.filter { if case .task = $0 { return true }; return false }.count == 5, "all five fixture tasks shown")
        list.stopUpdating()
        list.scheduler = nil
        list.tasksDidChange()
        precondition(list.rows.filter { if case .task = $0 { return true }; return false }.count == 5,
                     "A hidden Tasks tab skips scheduler-driven row updates")
        list.showCachedRows()
        precondition(list.rows.contains { if case .message("Background tasks are not available") = $0 { return true }; return false },
                     "Reopening Tasks renders the current scheduler state")
        list.scheduler = scheduler
        list.tasksDidChange()
        if case .running = scheduler.status("sync") {} else { preconditionFailure("adopted fixture run is shown as running") }
        precondition(Set(scheduler.failedTaskNames) == ["Backup photos", "Long export"], "failed and timed-out tasks drive the indicator")
        list.activateRow(taskRow(list, "sync"))
        let detailIndex = list.rows.firstIndex { if case .taskDetails = $0 { return true }; return false }!
        guard case .taskDetails(let syncModel, _) = list.rows[detailIndex] else { fatalError() }
        precondition(syncModel.tail.count == 5 && syncModel.canStop && syncModel.hasLiveOutput, "live output tail for a running task")
        precondition(TaskDetailsCell.fieldValues(syncModel).contains { $0.title == "Shell" && !$0.value.contains("(via zsh)") && $0.value.hasPrefix("/bin/zsh -c") },
                     "shell commands show the argv once")
        let errorLine = TaskDetailsCell.outputText(syncModel.tail)
        let warningAt = (errorLine.string as NSString).range(of: "warning").location
        precondition(errorLine.attribute(.foregroundColor, at: warningAt, effectiveRange: nil) as? NSColor == .systemOrange
                     && errorLine.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == .secondaryLabelColor,
                     "stderr lines are colored")
        let details = list.tableView(list.table, viewFor: nil, row: detailIndex) as! TaskDetailsCell
        let titles = details.subviews.compactMap { ($0 as? NSButton)?.title }
        precondition(titles.contains("Stop") && titles.contains("Edit…") && titles.contains("Open log") && titles.contains("Show in Finder") && titles.contains("Delete…"),
                     "details offer stop, edit, log, Finder and delete: \(titles)")
        layout(list, window)
        try cache(list.view, name: "task-running-dark")

        // Size a fresh offscreen window around the expanded row before laying it out.
        let ticking = ProcessListController()
        let run = FixtureRun()
        ticking.scheduler = try await UITaskFixtures.scheduler(in: root.appendingPathComponent("ticker"), run: run)
        ticking.selectTab(ProcessListController.tasksTab)
        ticking.showCachedRows()
        ticking.toggleTask("sync")
        let tickerWindow = NSWindow(contentViewController: ticking)
        layout(ticking, tickerWindow)
        let runningRow = taskRow(ticking, "sync")
        let runningDetails = runningRow + 1
        let visible = ticking.table.rows(in: ticking.table.visibleRect)
        precondition(NSLocationInRange(runningRow, visible) && NSLocationInRange(runningDetails, visible), "Running task and details must be visible")
        let runningCell = ticking.table.view(atColumn: 0, row: runningRow, makeIfNecessary: true) as! TaskCell
        guard case .taskDetails(let runningModel, _) = ticking.rows[runningDetails],
              case .running(let startedAt) = runningModel.status else { fatalError() }
        ticking.tickTasks(now: startedAt.addingTimeInterval(61))
        precondition(runningCell.statusLabel.stringValue == "Running · 1 min 01 s"
                     && ticking.table.view(atColumn: 0, row: runningRow, makeIfNecessary: false) === runningCell,
                     "The elapsed label changes on the existing row")

        let liveCell = ticking.table.view(atColumn: 0, row: runningDetails, makeIfNecessary: true) as! TaskDetailsCell
        let newTail = Array(repeating: "new fixture output", count: runningModel.tail.count)
        run.replaceTail(newTail)
        ticking.tickTasks()
        precondition(liveCell.subviews.contains { ($0 as? NSTextField)?.stringValue == newTail.joined(separator: "\n") }
                     && ticking.table.view(atColumn: 0, row: runningDetails, makeIfNecessary: false) === liveCell,
                     "Live output updates the existing details cell when the tail changes")
        let previousHeight = ticking.rows[runningDetails].height
        run.replaceTail(newTail + ["One more line"])
        ticking.tickTasks()
        precondition(ticking.rows[runningDetails].height == previousHeight + 14, "A new output line grows only its details row")
        ticking.stopUpdating()
        withExtendedLifetime(tickerWindow) {}

        list.activateRow(taskRow(list, "report"))
        let completedDetail = taskRow(list, "report") + 1
        try await waitUntil {
            guard case .taskDetails(let model, _) = list.rows[completedDetail] else { return false }
            return model.commandText.hasPrefix("/opt/homebrew/bin/gh") && model.logAvailable && !model.tail.isEmpty
        }
        guard case .taskDetails(let originalReport, _) = list.rows[completedDetail],
              let reportLog = originalReport.logPath else { fatalError() }
        precondition(!originalReport.tail.isEmpty)
        try Data("Changed fixture log contents\n".utf8).write(to: URL(fileURLWithPath: reportLog))
        list.tasksDidChange()
        list.tickTasks()
        guard case .taskDetails(let cachedReport, _) = list.rows[completedDetail] else { fatalError() }
        precondition(cachedReport.tail == originalReport.tail, "A finished run's immutable log tail is cached across redraws")

        try await scheduler.runNow("report")
        for _ in 0..<100 {
            if await network.isWaiting { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let waitingForNetwork = await network.isWaiting
        precondition(waitingForNetwork)
        list.tasksDidChange()
        guard case .taskDetails(let pending, _) = list.rows[completedDetail] else { fatalError() }
        precondition(pending.status == .waitingForNetwork && pending.canStop && pending.tail == cachedReport.tail && pending.logPath == reportLog)
        let pendingCell = list.tableView(list.table, viewFor: nil, row: completedDetail) as! TaskDetailsCell
        let pendingLabels = pendingCell.subviews.compactMap { $0 as? NSTextField }.filter { !$0.isHidden }.map(\.stringValue)
        precondition(pendingLabels.contains("Output of the last run") && !pendingLabels.contains("Output (live)"),
                     "A pending run labels the displayed output and log as belonging to the previous run")
        try await scheduler.stop("report")
        await network.release()

        list.activateRow(taskRow(list, "backup"))
        precondition(list.rows.filter { if case .taskDetails = $0 { return true }; return false }.count == 1, "only one task expands at a time")
        let backupDetail = taskRow(list, "backup") + 1
        try await waitUntil {
            guard case .taskDetails(let model, _) = list.rows[backupDetail] else { return false }
            return model.commandText.hasPrefix("/usr/bin/rsync")
        }
        guard case .taskDetails(let backupModel, _) = list.rows[backupDetail] else { fatalError() }
        let fields = TaskDetailsCell.fieldValues(backupModel)
        precondition(fields.contains { $0.title == "Last run" && $0.value.contains("Failed: exit 23") && $0.value.contains("not mounted") }, "last result with exit code and summary")
        precondition(fields.contains { $0.title == "Command" && $0.value.hasPrefix("/usr/bin/rsync -a") }, "command shows the exact argv")
        precondition(fields.contains { $0.title == "PATH" && $0.value.hasPrefix("default") && $0.toolTip.contains("/opt/homebrew/sbin") }
                     && fields.contains { $0.title == "Folder" && $0.mono }, "default PATH is collapsed with its full value in the tooltip")
        let backupCell = list.tableView(list.table, viewFor: nil, row: backupDetail) as! TaskDetailsCell
        let backupButtons = backupCell.subviews.compactMap { $0 as? NSButton }
        precondition(backupButtons.filter { ["Open log", "Show in Finder"].contains($0.title) }
            .allSatisfy { !$0.isEnabled && $0.toolTip?.hasPrefix("No log yet") == true }, "disabled log actions explain why")
        list.setQuery("rsync")
        precondition(list.rows.filter { if case .task = $0 { return true }; return false }.count == 1, "search filters tasks by command")
        list.setQuery("")
        let toggleRow = taskRow(list, "report")
        list.table.scrollRowToVisible(toggleRow)
        let cell = list.table.view(atColumn: 0, row: toggleRow, makeIfNecessary: true) as! TaskCell
        let lock = storeDirectory.appendingPathComponent(".tasks.lock")
        if FileManager.default.fileExists(atPath: lock.path) { try FileManager.default.removeItem(at: lock) }
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
        cell.toggle.state = .off
        cell.toggle.sendAction(cell.toggle.action, to: cell.toggle.target)
        try await waitUntil { cell.toggle.isEnabled }
        precondition(scheduler.tasks.first { $0.id == "report" }?.enabled == true && cell.toggle.state == .on,
                     "A failed config transaction restores the displayed switch from the committed task")
        try FileManager.default.removeItem(at: lock)
        cell.toggle.state = .off
        cell.toggle.sendAction(cell.toggle.action, to: cell.toggle.target)
        try await waitUntil { cell.toggle.isEnabled && scheduler.status("report") == .disabled }
        precondition(scheduler.tasks.first { $0.id == "report" }?.enabled == false && scheduler.status("report") == .disabled, "switch disables the task")
        precondition(list.rows.contains { if case .task(let model, _) = $0 { return model.task.id == "report" && !model.task.enabled }; return false }, "row reflects it")
        withExtendedLifetime(window) {}

        // Editor: what will run is visible before saving; secrets and sudo are refused.
        for dark in [true, false] {
            let editor = TaskEditorController(task: scheduler.tasks.first { $0.id == "backup" })
            let editorWindow = NSWindow(contentViewController: editor)
            editorWindow.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            editor.view.appearance = editorWindow.appearance
            editor.view.layoutSubtreeIfNeeded()
            editorWindow.setContentSize(editor.view.fittingSize)
            editor.view.layoutSubtreeIfNeeded()
            try await waitUntil { editor.preview.string.contains("[0] /usr/bin/rsync") }
            precondition(editor.preview.string.contains("[0] /usr/bin/rsync") && editor.preview.string.contains("[2] ~/Pictures/")
                         && editor.preview.string.contains("without administrator rights"), "preview lists argv: \(editor.preview.string)")
            try cache(editor.view, name: dark ? "task-editor-dark" : "task-editor-light")
            withExtendedLifetime(editorWindow) {}
        }
        let compactEditor = TaskEditorController(task: scheduler.tasks.first { $0.id == "backup" })
        let compactWindow = NSWindow(contentViewController: compactEditor)
        compactWindow.styleMask = [.titled, .closable]
        let visibleFrame = NSRect(x: 100, y: 45, width: 850, height: 570)
        TaskEditorWindow.fit(compactWindow, within: visibleFrame, centered: true)
        compactEditor.view.layoutSubtreeIfNeeded()
        let formScroll = compactEditor.view.subviews.compactMap { $0 as? NSScrollView }.first!
        let actions = compactEditor.view.subviews.compactMap { $0 as? NSStackView }.first!
        let actionsFrame = actions.frame
        precondition(visibleFrame.contains(compactWindow.frame) && formScroll.documentView!.frame.height > formScroll.contentSize.height,
                     "A weekly direct form fits a short screen by scrolling its contents")
        precondition(compactEditor.view.bounds.contains(actionsFrame) && !actionsFrame.intersects(formScroll.frame)
                     && actions.arrangedSubviews.compactMap { $0 as? NSButton }.map(\.title) == ["Cancel", "Save and Run", "Save"],
                     "Cancel, Save and Run and Save stay within the window outside the scroll view")
        try await waitUntil { compactEditor.preview.string.contains("[0] /usr/bin/rsync") }
        compactEditor.environment.string = (1...12).map { "export FIELD\($0)=example" }.joined(separator: "\n")
        compactEditor.saveTask()
        let errorsRect = compactEditor.errors.convert(compactEditor.errors.bounds, to: formScroll.documentView)
        precondition(formScroll.documentVisibleRect.intersects(errorsRect) && actions.frame == actionsFrame
                     && visibleFrame.contains(compactWindow.frame),
                     "Validation scrolls the error into view and keeps the action buttons visible")
        withExtendedLifetime(compactWindow) {}

        let editor = TaskEditorController(task: nil, defaultFolder: NSTemporaryDirectory())
        _ = editor.view
        editor.name.stringValue = "Check"
        editor.mode.selectedSegment = 1
        editor.script.string = "sudo echo hi"
        editor.changed()
        precondition(editor.current().validationErrors.contains { $0.contains("sudo") }, "sudo refused")
        editor.script.string = "echo hi"
        editor.environment.string = "API_TOKEN=abc"
        precondition(editor.current().validationErrors.contains { $0.contains("secret") }, "tokens refused")
        editor.environment.string = "MODE=fast"
        precondition(editor.current().validationErrors.isEmpty && editor.current().argv() == ["/bin/zsh", "-c", "echo hi"], "shell mode only when chosen")
        precondition(editor.preview.string.contains("PATH /opt/homebrew/bin"), "default PATH shown")
        let previewWindow = NSWindow(contentViewController: editor)
        previewWindow.setContentSize(editor.view.fittingSize)
        editor.view.layoutSubtreeIfNeeded()
        let shortHeight = editor.view.fittingSize.height
        let previewHeight = editor.preview.enclosingScrollView?.frame.height
        editor.script.string = String(repeating: "echo preview line\n", count: 150) + "echo preview-end"
        editor.changed()
        editor.view.layoutSubtreeIfNeeded()
        let longHeight = editor.view.fittingSize.height
        precondition(abs(longHeight - shortHeight) < 1, "the form grows from \(shortHeight) to \(longHeight) pt with a long preview")
        precondition(editor.preview.enclosingScrollView?.hasVerticalScroller == true, "the preview has a vertical scroller")
        precondition(previewHeight != nil && editor.preview.enclosingScrollView?.frame.height == previewHeight, "the preview viewport stays fixed")
        precondition(editor.preview.string.contains("echo preview-end"), "the preview includes the end of the script")
        editor.environment.string = (1...85).map { "export FIELD\($0)=example" }.joined(separator: "\n")
        editor.saveTask()
        editor.view.layoutSubtreeIfNeeded()
        precondition(editor.errors.stringValue.hasPrefix("85 problems")
                     && editor.errors.stringValue.split(separator: "\n").count == 4
                     && editor.view.fittingSize.height < longHeight + 100, "a large error list fits above the action buttons")
        withExtendedLifetime(previewWindow) {}
        editor.kind.selectItem(at: 0)
        editor.unit.selectItem(at: 1)
        editor.every.stringValue = String(Int.max)
        editor.changed()
        precondition(!editor.current().schedule.isValid, "an oversized hourly interval is rejected in preview and on save")
        let original = scheduler.tasks.first { $0.id == "backup" }!
        let conflictingEditor = TaskEditorController(task: original)
        _ = conflictingEditor.view
        var closed = false
        conflictingEditor.onClose = { closed = true }
        conflictingEditor.onSave = { try await scheduler.update($0, original: $1!) }
        conflictingEditor.executable.stringValue = "/usr/bin/false"
        conflictingEditor.changed()
        try await waitUntil { conflictingEditor.preview.string.contains("/usr/bin/false") }
        _ = try TaskStore(directory: storeDirectory).modify { config in
            let index = config.tasks.firstIndex { $0.id == original.id }!
            config.tasks[index].mode = .shell
            config.tasks[index].script = "echo latest"
        }
        conflictingEditor.saveTask()
        try await waitUntil { conflictingEditor.preview.string.contains("echo latest") }
        precondition(!closed && conflictingEditor.errors.stringValue == TaskScheduler.EditError.commandConflict(conflictingEditor.current()).localizedDescription
                     && conflictingEditor.current().argv() == ["/bin/zsh", "-c", "echo latest"]
                     && conflictingEditor.preview.string.contains("echo latest"), "a command conflict refreshes the form and refuses the save")
        conflictingEditor.script.string = "echo reapplied"
        conflictingEditor.saveTask()
        try await waitUntil { closed }
        precondition(closed && scheduler.tasks.first { $0.id == original.id }?.script == "echo reapplied",
                     "reapplying the command uses the refreshed baseline")
        let oldBin = root.appendingPathComponent("old-bin", isDirectory: true)
        let newBin = root.appendingPathComponent("new-bin", isDirectory: true)
        for bin in [oldBin, newBin] {
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: false)
            try FileManager.default.createSymbolicLink(at: bin.appendingPathComponent("fixture-command"),
                                                      withDestinationURL: URL(fileURLWithPath: "/usr/bin/true"))
        }
        var executionOriginal = original
        executionOriginal.executable = "fixture-command"
        executionOriginal.path = oldBin.path
        executionOriginal.workingDirectory = oldBin.path
        var executionLatest = executionOriginal
        executionLatest.environment["PATH"] = newBin.path
        executionLatest.workingDirectory = newBin.path
        let executionEditor = TaskEditorController(task: executionOriginal)
        var executionEditorClosed = false
        executionEditor.onClose = { executionEditorClosed = true }
        executionEditor.onSave = { _, _ in throw TaskScheduler.EditError.commandConflict(executionLatest) }
        _ = executionEditor.view
        try await waitUntil { executionEditor.preview.string.contains("[0] \(oldBin.path)/fixture-command") }
        executionEditor.arguments.string = "edited"
        executionEditor.changed()
        executionEditor.saveTask()
        try await waitUntil { executionEditor.preview.string.contains("[0] \(newBin.path)/fixture-command") }
        precondition(!executionEditorClosed && executionEditor.current() == executionLatest
                     && executionEditor.preview.string.contains("in   \(newBin.path)")
                     && executionEditor.errors.stringValue == TaskScheduler.EditError.commandConflict(executionLatest).localizedDescription,
                     "An execution-input conflict keeps the editor open and shows the refreshed PATH and folder")
        print("PASS: the editor reloads an execution-input conflict and retains its error after preview resolution")

        var unusual = scheduler.tasks.first { $0.id == "backup" }!
        unusual.arguments = ["one\nargument", "ends", #"\e"#, ""]
        unusual.environment = ["MULTILINE": "one\r\ntwo=three\\", "MODE": "original"]
        let unusualEditor = TaskEditorController(task: unusual)
        _ = unusualEditor.view
        unusualEditor.name.stringValue = "Renamed"
        precondition(unusualEditor.current().arguments == unusual.arguments
                     && unusualEditor.current().environment == unusual.environment, "renaming preserves untouched args and env exactly")
        unusualEditor.arguments.string = unusualEditor.arguments.string.replacingOccurrences(of: "ends", with: "edited")
        unusualEditor.environment.string = unusualEditor.environment.string.replacingOccurrences(of: "MODE=original", with: "MODE=edited")
        precondition(unusualEditor.current().arguments == ["one\nargument", "edited", #"\e"#, ""]
                     && unusualEditor.current().environment == ["MULTILINE": "one\r\ntwo=three\\", "MODE": "edited"],
                     "editing one entry preserves newlines, backslashes and trailing empty arguments")
        unusualEditor.arguments.string = "one\nargument\nends"
        unusualEditor.environment.string = "MULTILINE=single"
        precondition(unusualEditor.current().arguments == ["one", "argument", "ends"]
                     && unusualEditor.current().environment == ["MULTILINE": "single"], "edited args and env still use the form syntax")

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        func paste(_ text: String, into field: NSTextView) {
            field.string = ""
            field.setSelectedRange(NSRange(location: 0, length: 0))
            pasteboard.clearContents()
            precondition(pasteboard.setString(text, forType: .string))
            precondition(field.readSelection(from: pasteboard, type: .string))
        }
        paste("first\r\n" + #"second\r\nline"# + "\r\n", into: unusualEditor.arguments)
        paste("FIRST=yes\r\n" + #"SECOND=no\r\nline"# + "\r\n", into: unusualEditor.environment)
        precondition(unusualEditor.current().arguments == ["first", "second\r\nline"]
                     && unusualEditor.current().environment == ["FIRST": "yes", "SECOND": "no\r\nline"],
                     "CRLF paste splits form lines and preserves escaped CRLF inside values")

        // Menu bar: failure dot keeps size and alignment; orange count unaffected.
        for color in [NSColor.black, .white, .systemOrange] {
            let plain = StatusIcon.make(color: color, sleepDisabled: false)!
            for (sleep, failed) in [(false, true), (true, true), (true, false)] {
                let marked = StatusIcon.make(color: color, sleepDisabled: sleep, taskFailed: failed)!
                precondition(marked.size == plain.size && marked.alignmentRect == plain.alignmentRect, "indicators never resize the icon")
            }
        }
        let icon = StatusIcon.make(color: .white, sleepDisabled: true, taskFailed: true)!
        let view = NSImageView(frame: NSRect(origin: .zero, size: NSSize(width: icon.size.width * 4, height: icon.size.height * 4)))
        view.image = icon
        view.imageScaling = .scaleProportionallyUpOrDown
        view.appearance = NSAppearance(named: .darkAqua)
        let backdrop = UIBackgroundView(frame: view.frame)
        backdrop.appearance = view.appearance
        backdrop.addSubview(view)
        try cache(backdrop, name: "status-icon-task-failed")
        precondition(app.windows.allSatisfy { !$0.isVisible }, "Checks must never show windows")
        print("PASS: tasks tab (grid, states, live tail, one expansion, search, switch), editor preview and validation, failure dot")
    }
}

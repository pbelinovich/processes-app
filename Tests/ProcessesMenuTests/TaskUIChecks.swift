import AppKit
import Testing
@testable import ProcessesMenu

// Offscreen renders of the Tasks tab and the editor in light and dark themes, plus grid and interaction checks.
// Uses a fixture scheduler that never launches anything. No window is shown and focus never changes.

@Suite(.serialized) @MainActor
struct TaskUIChecks {
    init() { NSApplication.shared.setActivationPolicy(.prohibited) }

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
            guard let continuation = pending.removeValue(forKey: executable) else {
                Issue.record("No pending lookup for \(executable)")
                return
            }
            continuation.resume(returning: .init(path: path, isExecutable: true))
        }
    }

    private struct TimedOut: Error {}

    /// Polls every 10 ms. Limits are five times the former ones so a loaded machine never fails a passing check.
    @MainActor
    private func waitUntil(attempts: Int = 200, _ condition: () async -> Bool,
                                  sourceLocation: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<(attempts * 5) {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Timed out waiting for the task UI", sourceLocation: sourceLocation)
        throw TimedOut()
    }

    @Test func previewResolution() async throws {
        let lookups = HeldPreviewLookups()
        let pool = TaskPreviewLookupPool { await lookups.resolve($0) }
        let resolver = TaskPreviewResolver(pool: pool)
        var first = TaskDefinition(name: "Preview", executable: "obsolete", workingDirectory: "/tmp", schedule: .daily(hour: 12, minute: 0))
        first.path = "/old"
        var second = first
        second.executable = "current"
        second.environment["PATH"] = "/updated"
        var updates = 0
        #expect(resolver.command(for: first) { Issue.record("An obsolete lookup published") } == nil)
        try await waitUntil { await lookups.lookups.count == 1 }
        #expect(resolver.command(for: second) { updates += 1 } == nil)
        try await waitUntil { await lookups.lookups.count == 2 }
        await lookups.complete("current", at: "/updated/current")
        try await waitUntil { updates == 1 }
        await lookups.complete("obsolete", at: "/old/obsolete")
        second.arguments = ["new argument"]
        second.timeoutMinutes = 90
        let cached = resolver.command(for: second) { Issue.record("Reused lookup must not publish again") }
        #expect(cached?.argv == ["/updated/current", "new argument"], "Arguments and unrelated edits reuse the executable lookup")
        let paths = await lookups.lookups.map(\.path)
        #expect(paths == ["/old", "/updated"], "A current lookup can finish while the obsolete lookup is still blocked")
    }

    /// A local absolute command previews and saves with both probe slots blocked.
    @Test func localPreviewWithBlockedLookups() async throws {
        let lookups = HeldPreviewLookups()
        let pool = TaskPreviewLookupPool { await lookups.resolve($0) }
        let rowResolver = TaskPreviewResolver(pool: pool)
        let task = TaskDefinition(name: "Network preview", executable: "blocked-row", workingDirectory: "/tmp", schedule: .daily(hour: 12, minute: 0))
        #expect(rowResolver.command(for: task) {} == nil)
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
        #expect(editor.preview.string.contains("[0] /usr/bin/true"),
                     "An absolute path can be previewed with both shared workers blocked")
        editor.saveTask()
        try await waitUntil { saved?.executable == "/usr/bin/true" && editor.canDismiss }
        let held = await lookups.lookups.map(\.executable)
        #expect(held == ["blocked-row", "blocked-editor"], "Only two executable probes are active across the row and editor")

        await lookups.complete("blocked-editor", at: "/obsolete/blocked-editor")
        try await waitUntil { await lookups.lookups.count == 3 }
        let completed = await lookups.lookups.map(\.executable)
        #expect(completed.last == "/usr/bin/true" && editor.preview.string.contains("[0] /usr/bin/true"),
                     "Only the newest queued lookup starts, and an obsolete result cannot replace the saved preview")
        await lookups.complete("/usr/bin/true", at: "/usr/bin/true")
        await lookups.complete("blocked-row", at: "/obsolete/blocked-row")
    }

    /// A pending save commits first responder input and blocks edits, dismissal and replacement.
    @Test func pendingSave() async throws {
        let task = TaskDefinition(name: "Fixture", mode: .shell, script: "echo fixture",
                                  workingDirectory: "/tmp", schedule: .daily(hour: 12, minute: 0))
        let host = TaskEditorWindow()
        let editor = TaskEditorController(task: task)
        let window = try #require(host.replace(with: editor))
        let replacement = TaskEditorController(task: task)
        let actions = try #require(editor.view.subviews.compactMap { $0 as? NSStackView }.first)
        let cancel = try #require(actions.arrangedSubviews.compactMap { $0 as? NSButton }.first)
        let save = try #require(actions.arrangedSubviews.compactMap { $0 as? NSButton }.last)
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
        #expect(window.makeFirstResponder(editor.name))
        let fieldEditor = try #require(editor.name.currentEditor() as? NSTextView)
        fieldEditor.string = "Committed field editor value"
        editor.saveTask()
        editor.saveTask()
        try await waitUntil { completion != nil }
        #expect(submitted.count == 1 && submitted[0].name == "Committed field editor value",
                     "Save commits active field editing before capturing the form")
        #expect(editor.name.currentEditor() == nil && !editor.name.isEnabled && !editor.timeout.isEnabled
                     && !editor.mode.isEnabled && !editor.kind.isEnabled && !editor.network.isEnabled
                     && editor.weekdays.allSatisfy { !$0.isEnabled } && !editor.script.isEditable
                     && !editor.arguments.isEditable && !editor.environment.isEditable
                     && chooserButtons.count == 2 && chooserButtons.allSatisfy { !$0.isEnabled },
                     "The entire form and both pickers are frozen while the transaction is pending")
        #expect(!cancel.isEnabled && !save.isEnabled && save.title == "Saving…"
                     && !host.windowShouldClose(window) && host.replace(with: replacement) == nil,
                     "Cancel, title-bar close and replacing the current editor are blocked while saving")

        completion?.resume(throwing: TaskScheduler.EditError.unavailable)
        completion = nil
        try await waitUntil { editor.canDismiss }
        #expect(host.windowShouldClose(window) && editor.name.isEnabled && editor.kind.isEnabled && editor.script.isEditable
                     && chooserButtons.allSatisfy(\.isEnabled) && cancel.isEnabled && save.isEnabled
                     && !editor.limit.isEnabled && editor.errors.stringValue == TaskScheduler.EditError.unavailable.localizedDescription,
                     "A failed Save unfreezes the editor and shows its error without enabling an inactive catch-up limit")

        editor.saveTask()
        try await waitUntil { completion != nil }
        completion?.resume()
        completion = nil
        try await waitUntil { editor.canDismiss }
        #expect(submitted.count == 2 && host.replace(with: replacement) != nil,
                     "A committed Save closes and another editor can replace it")
    }

    /// Refresh and reopen detect log removal and restoration, preserving completed tails.
    @Test func logRecovery() async throws {
        let root = try makeTemporaryDirectory("processes-task-ui")
        defer { try? FileManager.default.removeItem(at: root) }
        for reopen in [false, true] {
            let list = ProcessListController(captureSnapshot: { _ in .empty },
                sampleSystem: { .init(cpuPercent: nil, memoryBytes: nil, freeDiskBytes: nil, uptime: 0) })
            let scheduler = try await UITaskFixtures.scheduler(in: root.appendingPathComponent(reopen ? "reopen" : "refresh"))
            list.scheduler = scheduler
            let path = try #require(scheduler.runtime("report")?.history.last?.logPath)
            let log = URL(fileURLWithPath: path)
            let temporarilyMoved = log.appendingPathExtension("held")
            try FileManager.default.moveItem(at: log, to: temporarilyMoved)
            list.selectTab(ProcessListController.tasksTab)
            list.showCachedRows()
            defer { list.stopUpdating() }
            list.toggleTask("report")
            await list.waitForTaskLogPreview()

            let detailIndex = try #require(list.rows.firstIndex { if case .taskDetails = $0 { return true }; return false })
            func logState() throws -> (available: Bool, tail: [String], controlsEnabled: Bool) {
                guard case .taskDetails(let model, _) = list.rows[detailIndex] else {
                    Issue.record("The expanded task keeps its details row")
                    throw TimedOut()
                }
                let cell = try #require(list.tableView(list.table, viewFor: nil, row: detailIndex) as? TaskDetailsCell)
                let controls = cell.subviews.compactMap { $0 as? NSButton }.filter {
                    $0.title == "Open log" || $0.title == "Show in Finder"
                }
                #expect(controls.count == 2 && controls.allSatisfy { $0.isEnabled == model.logAvailable })
                return (model.logAvailable, model.tail, controls.allSatisfy(\.isEnabled))
            }
            #expect(try !logState().available && logState().tail.isEmpty && !logState().controlsEnabled)
            try FileManager.default.moveItem(at: temporarilyMoved, to: log)
            list.tasksDidChange()
            await list.waitForTaskLogPreview()
            #expect(try !logState().available, "Ordinary row changes retain an unavailable preview")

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
            let recovered = try logState()
            #expect(recovered.available && !recovered.tail.isEmpty && recovered.controlsEnabled,
                         "Refresh and reopening independently retry unavailable logs for the same run")
            try FileManager.default.moveItem(at: log, to: temporarilyMoved)
            list.tasksDidChange()
            #expect(try logState().available, "An ordinary row refresh uses cached availability")
            await revalidate()
            let removed = try logState()
            #expect(!removed.available && !removed.controlsEnabled && removed.tail == recovered.tail,
                         "Revalidating a removed log disables both actions and retains its completed tail")

            try Data("different fixture output\n".utf8).write(to: log)
            await revalidate()
            let restored = try logState()
            #expect(restored.available && restored.controlsEnabled && restored.tail == recovered.tail,
                         "When the file returns, both actions recover and the original tail remains cached")
        }
    }

    /// The Run now button rejects stale command, environment bytes and generation, then accepts the refreshed row.
    @Test func runButtonExpectation() async throws {
        let directory = try makeTemporaryDirectory("processes-task-ui")
        defer { try? FileManager.default.removeItem(at: directory) }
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
        #expect(!runButton(in: TaskDetailsCell(model: unresolved, fullHistory: false)).isEnabled,
                     "Run now is unavailable until an exact command is displayed")
        let staleCommand = shownCell()
        let originalGeneration = scheduler.tasks[0].creationID
        #expect(staleCommand.subviews.compactMap { $0 as? NSTextField }.contains { $0.stringValue == "/bin/echo shown" })
        let edit = TaskCLI.run(["ProcessesMenu", "--update-task", "-"], environment: .init(
            store: store, readInput: { _ in Data(#"{"id":"clicked","arguments":["edited"]}"#.utf8) }))
        #expect(edit.code == 0)
        runButton(in: staleCommand).performClick(nil)
        try await waitUntil { footerShows(.runPreviewChanged) }
        #expect(launcher.requests.isEmpty && scheduler.tasks[0].creationID == originalGeneration,
                     "The actual button refuses a newer command from the same task generation")
        let staleEncoding = shownCell()
        #expect(staleEncoding.subviews.compactMap { $0 as? NSTextField }.contains { $0.stringValue == "/bin/echo edited" },
                     "The row refreshes to show the committed new argv")

        let encoded = TaskCLI.run(["ProcessesMenu", "--update-task", "-"], environment: .init(
            store: store, readInput: { _ in Data(#"{"id":"clicked","environment":{"FIXTURE_MODE":"e\u0301"}}"#.utf8) }))
        #expect(encoded.code == 0)
        runButton(in: staleEncoding).performClick(nil)
        try await waitUntil {
            footerShows(.runPreviewChanged) && scheduler.tasks[0].environment["FIXTURE_MODE"]?.hasSameUTF8(as: "e\u{0301}") == true
        }
        #expect(launcher.requests.isEmpty, "The actual button rejects an encoding-only CLI edit without an unrelated name edit")
        let staleGeneration = shownCell()

        _ = try store.modify(now: { now }) { $0.tasks.removeAll() }
        task.arguments = ["edited"]
        task.environment["FIXTURE_MODE"] = "e\u{0301}"
        let replacement = try store.modify(now: { now }) { $0.tasks.append(task) }.tasks[0]
        runButton(in: staleGeneration).performClick(nil)
        try await waitUntil { footerShows(.staleTask) }
        #expect(launcher.requests.isEmpty && replacement.creationID != originalGeneration,
                     "The clicked cell cannot run a replacement with identical displayed argv")

        runButton(in: shownCell()).performClick(nil)
        try await waitUntil { launcher.requests.count == 1 && !footerShows(.staleTask) }
        await scheduler.waitUntilIdle()
        #expect(launcher.requests[0].argv == ["/bin/echo", "edited"] &&
                     launcher.requests[0].environment["FIXTURE_MODE"]?.hasSameUTF8(as: "e\u{0301}") == true,
                     "A new click authorizes the refreshed command and environment bytes")
    }

    /// Save and Run saves first, then runs the shown command through the checked Run now path.
    @Test func saveAndRun() async throws {
        let directory = try makeTemporaryDirectory("processes-task-ui")
        defer { try? FileManager.default.removeItem(at: directory) }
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
        #expect(editor.saveAndRunButton.isEnabled && editor.preview.string.contains("[1] saved"))
        editor.saveAndRun()
        try await waitUntil { closed && launcher.requests.count == 1 }
        await scheduler.waitUntilIdle()
        #expect(launcher.requests[0].argv == ["/bin/echo", "saved"] && scheduler.tasks.count == 1,
                     "Save and Run adds the task, then runs the previewed argv once")

        var changed = scheduler.tasks[0]
        changed.arguments = ["not saved"]
        list.runSavedTask(changed, argv: ["/bin/echo", "not saved"])
        #expect(launcher.requests.count == 1 && list.view.subviews.compactMap { $0 as? NSTextField }
            .contains { $0.stringValue == TaskScheduler.EditError.runPreviewChanged.localizedDescription },
                     "Save and Run refuses an argv that differs from the saved task")
    }

    /// Durations and schedules carry units; a literal ~ argument is warned about and can be expanded.
    @Test func formatsAndTilde() async throws {
        #expect(TaskFormat.duration(41) == "41 s" && TaskFormat.duration(65) == "1 min 05 s"
                     && TaskFormat.duration(3720) == "1 h 02 min", "durations carry units")
        #expect(TaskFormat.schedule(.interval(minutes: 1440)) == "Every 24 h" && TaskFormat.schedule(.interval(minutes: 2880)) == "Every 2 days"
                     && TaskFormat.schedule(.daily(hour: 9, minute: 0)) == "Daily at 09:00", "interval schedules never read as daily")
        let context = TaskRowModel.DateContext()
        let date = Date()
        #expect(TaskFormat.when(date, in: context) == TaskFormat.when(date, in: context))

        let home = NSHomeDirectory()
        let task = TaskDefinition(name: "Backup", executable: "/usr/bin/rsync", arguments: ["-a", "~/Pictures/", "/Volumes/B/"],
                                  workingDirectory: "/tmp", schedule: .daily(hour: 9, minute: 0))
        let editor = TaskEditorController(task: task)
        _ = editor.view
        try await waitUntil { editor.preview.string.contains("[0] /usr/bin/rsync") }
        #expect(!editor.tildeWarning.isHiddenOrHasHiddenAncestor
                     && editor.tildeWarning.stringValue == "~ is not expanded without a shell: rsync gets a literal ~/Pictures/."
                     && editor.preview.string.contains("[2] ~/Pictures/"), "a literal ~ argument is warned about, and previewed as is: \(editor.tildeWarning.isHiddenOrHasHiddenAncestor) \(editor.tildeWarning.stringValue) \(editor.preview.string)")
        editor.mode.selectedSegment = 1
        editor.changed()
        #expect(editor.tildeWarning.isHiddenOrHasHiddenAncestor, "shell mode expands ~ itself")
        editor.mode.selectedSegment = 0
        editor.changed()
        editor.expandTilde.performClick(nil)
        #expect(editor.current().arguments == ["-a", home + "/Pictures/", "/Volumes/B/"]
                     && editor.tildeWarning.isHiddenOrHasHiddenAncestor
                     && editor.preview.string.contains("[2] \(home)/Pictures/"), "Expand ~ rewrites only leading ~ and the preview follows")
    }

    /// CLI feedback is scoped to Tasks and successful submissions clear only matching errors.
    @Test func cliRunFeedback() async throws {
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
        #expect(footerContains("“second”. Latest rejection"), "The latest failed CLI submission identifies its task")
        report("unrelated")
        #expect(footerContains("Latest rejection"), "An unrelated success does not clear the currently displayed rejection")
        report("second")
        #expect(footerContains("Original rejection") && !footerContains("Latest rejection"),
                     "Success clears only the matching task's rejection and reveals the other unresolved task")

        for tab in [0, 1] {
            list.selectTab(tab)
            #expect(!footerContains("CLI run rejected"), "Process tabs never show task CLI feedback")
        }
        list.selectTab(ProcessListController.tasksTab)
        list.refreshNow()
        #expect(footerContains("Original rejection"), "A refresh retains feedback for the unresolved task")

        let older = list.beginCLIRunRequest(for: "first")
        report("first")
        list.finishCLIRunRequest(for: "first", token: older, rejection: "Late rejection")
        #expect(!footerContains("CLI run rejected") && footerContains("Tasks"),
                     "Successful submission clears its error and an older response cannot restore it")
    }

    /// A visible Tasks tab refreshes relative dates at rollover and on Refresh.
    @Test func taskDateRefresh() async throws {
        let directory = try makeTemporaryDirectory("processes-task-ui")
        defer { try? FileManager.default.removeItem(at: directory) }
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let fixtureNow = try #require(utc.date(from: DateComponents(year: 2027, month: 1, day: 6, hour: 13)))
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

        #expect(reportTitle().contains("next tomorrow "), "The next run begins on the following calendar day")
        displayNow = utc.startOfDay(for: try #require(utc.date(byAdding: .day, value: 1, to: fixtureNow)))
        try await waitUntil(attempts: 500) { !reportTitle().contains("next tomorrow ") }
        displayNow = fixtureNow
        list.refreshNow()
        #expect(reportTitle().contains("next tomorrow "), "Explicit Refresh updates Tasks date labels synchronously")
    }

    /// TASK-R7-7/8: "On the clock" and retries in the editor, row title, details and history.
    /// On the clock and retry controls in the editor; retry time in the row, details and history.
    /// Log lines put the time in its own column, so a truncated line cannot pull its text left (it squeezes spaces).
    @Test func outputTimeColumn() {
        let lines = ["16:37:00   Скачивание и сверка списков", "16:37:31   RESULT " + String(repeating: "x", count: 300),
                     "10:00:33 ! ВНИМАНИЕ voice-discord", "live line without a time", "16:37:31 -  not a marker"]
        let columns = TaskDetailsCell.outputColumns(lines)
        #expect(columns.times.string == "16:37:00\n16:37:31\n10:00:33 !\n\n", "times, with the stderr marker: \(columns.times.string)")
        #expect(columns.text.string.components(separatedBy: "\n") == ["Скачивание и сверка списков", "RESULT " + String(repeating: "x", count: 300),
                                                                      "ВНИМАНИЕ voice-discord", "live line without a time", "16:37:31 -  not a marker"])
        let warning = (columns.text.string as NSString).range(of: "ВНИМАНИЕ").location
        #expect(columns.text.attribute(.foregroundColor, at: warning, effectiveRange: nil) as? NSColor == .systemOrange, "stderr text stays orange")
        #expect(TaskDetailsCell.outputColumns(["live a", "live b"]).times.length == 0, "live output without times has no time column")
    }

    /// The details show only the newest few runs; the rest stay behind "Show all N".
    @Test func collapsedHistoryShowsNewestThree() async throws {
        let directory = try makeTemporaryDirectory("processes-task-ui")
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = TaskScheduler(store: TaskStore(directory: directory), launcher: RecordingRunLauncher(), network: FixtureNetwork())
        await scheduler.start()
        let task = TaskDefinition(name: "Often", executable: "/bin/echo", workingDirectory: directory.path, schedule: .daily(hour: 12, minute: 0))
        try await scheduler.add(task)
        for _ in 0..<5 {
            try await scheduler.runNow(task.id)
            await scheduler.waitUntilIdle()
        }
        let model = TaskRowModel(scheduler.tasks[0], scheduler: scheduler, expanded: true, dateContext: .init())
        #expect(model.history.count == 5)
        let collapsed = TaskDetailsCell.visibleHistory(model, full: false)
        #expect(collapsed.map(\.id) == model.history.reversed().prefix(3).map(\.id), "three newest runs, newest first")
        #expect(TaskDetailsCell.visibleHistory(model, full: true).count == 5, "Show all lists every kept run")
        let cell = TaskDetailsCell(model: model, fullHistory: false)
        #expect(cell.subviews.compactMap { $0 as? NSButton }.contains { $0.title == "Show all 5" })
    }

    @Test func clockAndRetry() async throws {
        let directory = try makeTemporaryDirectory("processes-task-ui")
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(TaskFormat.schedule(.interval(minutes: 15, alignToClock: true)) == "Every 15 min (on the clock)"
                     && TaskFormat.schedule(.interval(minutes: 1440, alignToClock: true)) == "Every 24 h (on the clock)",
                     "aligned intervals say so, consistent with the Every 24 h override")
        let editor = TaskEditorController(task: TaskDefinition(name: "Aligned", executable: "/bin/echo", workingDirectory: "/tmp",
                                                                schedule: .interval(minutes: 15, alignToClock: true)))
        _ = editor.view
        #expect(editor.onClock.state == .on && editor.onClock.isEnabled && editor.current().schedule == .interval(minutes: 15, alignToClock: true),
                     "the editor loads an aligned interval")
        editor.every.stringValue = "7"
        editor.changed()
        #expect(!editor.onClock.isEnabled && editor.onClock.toolTip == TaskSchedule.alignmentProblem
                     && editor.current().schedule == .interval(minutes: 7), "an interval that does not divide 24 h disables the checkbox and explains why")
        editor.every.stringValue = "2"
        editor.unit.selectItem(at: 1)
        editor.changed()
        #expect(editor.onClock.isEnabled && editor.current().schedule == .interval(minutes: 120, alignToClock: true), "2 h can be aligned")
        #expect(editor.current().retry == nil && !editor.retryCount.isEnabled, "no retry by default; its fields are disabled")
        editor.retryEnabled.state = .on
        editor.changed()
        #expect(editor.retryCount.isEnabled && editor.current().retry == TaskRetryPolicy(count: 3, delayMinutes: 5), "retry defaults: 3 × 5 min")
        editor.retryCount.stringValue = "9"
        editor.changed()
        #expect(editor.current().validationErrors(checkWorkingDirectory: false) == [TaskRetryPolicy.rangeProblem], "retry count is limited")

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
        #expect(model.soonerRetry?.attempt == RetryAttempt(number: 1, total: 2), "the row knows the pending retry")
        #expect(TaskCell.title(model).string.contains(" · retry at \(retryTime)"), "the row shows the retry time: \(TaskCell.title(model).string)")
        let fields = TaskDetailsCell.fieldValues(model)
        #expect(fields.contains { $0.title == "Schedule" && $0.value.contains("Every hour (on the clock)") && $0.value.contains("retry 2× / 5 min") },
                     "the Schedule line mentions on the clock and the retry policy")
        #expect(fields.contains { $0.title == "Next run" && $0.value.hasPrefix("retry 1/2 at \(retryTime) · then ") }, "Next run shows the retry first")
        var record = try #require(scheduler.runtime(task.id)?.history.last)
        record.trigger = .retry
        record.retry = RetryAttempt(number: 1, total: 2)
        #expect(TaskHistoryRow(record, dates: context).labels[4].stringValue == "retry 1/2", "history shows retry n/N")
    }

    // MARK: Offscreen renders, interactions and editor checks (formerly the body of `main`).

    private static func cache(_ view: NSView, name: String) throws {
        let output = screenshotDirectory
        try FileManager.default.createDirectory(atPath: output, withIntermediateDirectories: true)
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds), "No bitmap")
        view.appearance?.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: bitmap) }
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: output).appendingPathComponent(name + ".png"))
        print("offscreen \(name) → \(output)/\(name).png")
    }

    private static func controller(in storeDirectory: URL, dark: Bool, login: Bool = true,
                                   network: any NetworkWaiter = FixtureNetwork()) async throws -> (ProcessListController, NSWindow) {
        let controller = ProcessListController()
        controller.scheduler = try await UITaskFixtures.scheduler(in: storeDirectory, network: network)
        controller.loginItemEnabled = { login }
        let window = NSWindow(contentViewController: controller)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        controller.view.appearance = window.appearance
        controller.systemSummary.update(SystemInformation(cpuPercent: 23, memoryBytes: 10_737_418_240, freeDiskBytes: 137_438_953_472, uptime: 98_040))
        controller.selectTab(ProcessListController.tasksTab)
        controller.showCachedRows()
        return (controller, window)
    }

    private static func layout(_ controller: ProcessListController, _ window: NSWindow) {
        window.setContentSize(controller.preferredContentSize)
        controller.view.layoutSubtreeIfNeeded()
        controller.table.layoutSubtreeIfNeeded()
        controller.view.displayIfNeeded()
    }

    private static func taskRow(_ controller: ProcessListController, _ id: String) throws -> Int {
        try #require(controller.rows.firstIndex { if case .task(let model, _) = $0 { return model.task.id == id }; return false })
    }

    private static func expectNoVisibleWindows() {
        #expect(NSApplication.shared.windows.allSatisfy { !$0.isVisible }, "Checks must never show windows")
    }

    /// The fixture scheduler's tasks, for editor checks that start from the "backup" task.
    private static func fixtureScheduler(in root: URL) async throws -> (TaskScheduler, URL) {
        let storeDirectory = root.appendingPathComponent("store")
        return (try await UITaskFixtures.scheduler(in: storeDirectory), storeDirectory)
    }

    /// Offscreen tasks-dark/-light and task-expanded-dark/-light renders; task rows follow the 12/42/548 grid,
    /// long titles truncate to one line and status has a symbol and accessibility label.
    @Test(arguments: [true, false])
    func tasksTabGridAndRenders(dark: Bool) async throws {
        let root = try makeTemporaryDirectory("processes-task-ui")
        defer { try? FileManager.default.removeItem(at: root) }
        let (list, window) = try await Self.controller(in: root.appendingPathComponent("store-list"), dark: dark)
        await Task.yield()
        Self.layout(list, window)
        try Self.cache(list.view, name: dark ? "tasks-dark" : "tasks-light")
        // Grid: chevron 12, dot 28, title 42, switch at trailing − 12.
        for row in list.rows.indices {
            guard let cell = list.table.view(atColumn: 0, row: row, makeIfNecessary: true) as? TaskCell else { continue }
            cell.layoutSubtreeIfNeeded()
            #expect(abs(cell.convert(cell.chevron.frame, to: list.view).minX - 12) < 0.1, "task chevron on the 12 pt line")
            #expect(abs(cell.convert(cell.titleLabel.frame, to: list.view).minX - 42) < 0.1, "task title on the 42 pt line")
            #expect(abs(cell.convert(cell.toggle.frame, to: list.view).maxX - 548) < 0.5, "switch ends at trailing − 12")
            #expect(cell.statusLabel.frame.maxX <= cell.toggle.frame.minX - 8 + 0.1 && cell.titleLabel.frame.maxX <= cell.statusLabel.frame.minX - 8 + 0.1,
                         "title, status and switch never overlap")
        }
        let statusEdges = Set(list.rows.indices.compactMap { row in
            (list.table.view(atColumn: 0, row: row, makeIfNecessary: true) as? TaskCell).map { cell in
                cell.layoutSubtreeIfNeeded()
                return cell.statusLabel.frame.minX
            }
        })
        #expect(statusEdges.count == 1, "every task row has the same status column, so titles end on one line: \(statusEdges)")
        // A long title stays on one line: next run first, schedule truncated with an ellipsis.
        let backupCell = try #require(list.table.view(atColumn: 0, row: try Self.taskRow(list, "backup"), makeIfNecessary: true) as? TaskCell)
        backupCell.layoutSubtreeIfNeeded()
        let title = backupCell.titleLabel
        let style = title.attributedStringValue.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        let shown = title.stringValue
        let prefix = NSAttributedString(attributedString: title.attributedStringValue.attributedSubstring(
            from: NSRange(location: 0, length: (shown as NSString).range(of: " · Mon").location)))
        let titleCell = try #require(title.cell)
        #expect(style?.lineBreakMode == .byTruncatingTail && titleCell.wraps == false && title.maximumNumberOfLines == 1
                     && shown.hasPrefix("Backup photos · next ") && shown.hasSuffix("Mon, Wed, Fri at 09:30")
                     && title.attributedStringValue.size().width > title.frame.width
                     && prefix.size().width < title.frame.width
                     && titleCell.cellSize(forBounds: NSRect(x: 0, y: 0, width: title.frame.width, height: 1000)).height < 20,
                     "the row title is one truncated line that keeps the next run visible: \(shown)")
        #expect(backupCell.statusIcon.image != nil && backupCell.statusIcon.accessibilityLabel() == "Failed: exit 23",
                     "status has a symbol and an accessibility label, not only a color")
        withExtendedLifetime(window) {}
        // A fresh controller: resizing an already laid-out offscreen window does not move the header.
        let (expanded, expandedWindow) = try await Self.controller(in: root.appendingPathComponent("store-expanded"), dark: dark)
        expanded.toggleTask("report")
        try await waitUntil {
            expanded.rows.contains { if case .taskDetails(let model, _) = $0 { return model.commandText.hasPrefix("/opt/homebrew/bin/gh") }; return false }
        }
        Self.layout(expanded, expandedWindow)
        try Self.cache(expanded.view, name: dark ? "task-expanded-dark" : "task-expanded-light")
        withExtendedLifetime(expandedWindow) {}
        Self.expectNoVisibleWindows()
    }

    /// Tasks tab interactions and states: login checkbox, date labels, hidden-tab updates, running details with live
    /// tail (offscreen task-running-dark render), cached finished tails, a run waiting for the network, one expansion,
    /// search by command and the enable switch with a failed and a committed transaction.
    @Test func tasksTabInteractions() async throws {
        let root = try makeTemporaryDirectory("processes-task-ui")
        defer { try? FileManager.default.removeItem(at: root) }
        let network = HeldNetwork()
        let storeDirectory = root.appendingPathComponent("store-list")
        let (list, window) = try await Self.controller(in: storeDirectory, dark: true, login: false, network: network)
        Self.layout(list, window)
        #expect(list.openAtLogin.state == .off && list.openAtLogin.title == "Open at login", "login checkbox reflects the system state")
        #expect(!list.openAtLogin.frame.intersects(list.preventSleep.frame) && list.view.bounds.contains(list.openAtLogin.frame)
                     && abs(list.openAtLogin.frame.maxX - 548) < 1, "login checkbox sits right of the sleep checkbox without overlap")
        var requested: Bool?
        list.onSetLoginItem = { requested = $0 }
        list.openAtLogin.performClick(nil)
        #expect(requested == true, "clicking the checkbox asks to open at login")
        let scheduler = try #require(list.scheduler)
        let scheduledTask = try #require(scheduler.tasks.first { $0.id == "report" })
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let today = TaskRowModel.DateContext(now: date, calendar: calendar)
        let tomorrow = TaskRowModel.DateContext(now: date.addingTimeInterval(86_400), calendar: calendar)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 3 * 3600))
        let newZone = TaskRowModel.DateContext(now: date, calendar: calendar)
        func scheduledRow(_ context: TaskRowModel.DateContext) -> ProcessRow {
            .task(TaskRowModel(scheduledTask, scheduler: scheduler, expanded: false, dateContext: context), false)
        }
        let initialRow = scheduledRow(today)
        #expect(initialRow.hasSameContent(as: scheduledRow(today)))
        #expect(!initialRow.hasSameContent(as: scheduledRow(tomorrow)) && !initialRow.hasSameContent(as: scheduledRow(newZone)),
                     "The same scheduled instant can need a different label after a day or time-zone change")
        #expect(list.rows.contains { if case .notice(let text, _, _) = $0 { return text.contains("login") }; return false },
                     "a notice explains that missed tasks need the app to open at login")
        #expect(list.rows.filter { if case .task = $0 { return true }; return false }.count == 5, "all five fixture tasks shown")
        list.stopUpdating()
        list.scheduler = nil
        list.tasksDidChange()
        #expect(list.rows.filter { if case .task = $0 { return true }; return false }.count == 5,
                     "A hidden Tasks tab skips scheduler-driven row updates")
        list.showCachedRows()
        #expect(list.rows.contains { if case .message("Background tasks are not available") = $0 { return true }; return false },
                     "Reopening Tasks renders the current scheduler state")
        list.scheduler = scheduler
        list.tasksDidChange()
        if case .running = scheduler.status("sync") {} else { Issue.record("adopted fixture run is shown as running") }
        #expect(Set(scheduler.failedTaskNames) == ["Backup photos", "Long export"], "failed and timed-out tasks drive the indicator")
        list.activateRow(try Self.taskRow(list, "sync"))
        let detailIndex = try #require(list.rows.firstIndex { if case .taskDetails = $0 { return true }; return false })
        guard case .taskDetails(let syncModel, _) = list.rows[detailIndex] else {
            Issue.record("the expanded running task shows its details")
            return
        }
        #expect(syncModel.tail.count == 5 && syncModel.canStop && syncModel.hasLiveOutput, "live output tail for a running task")
        #expect(TaskDetailsCell.fieldValues(syncModel).contains { $0.title == "Shell" && !$0.value.contains("(via zsh)") && $0.value.hasPrefix("/bin/zsh -c") },
                     "shell commands show the argv once")
        let errorLine = TaskDetailsCell.outputText(syncModel.tail)
        let warningAt = (errorLine.string as NSString).range(of: "warning").location
        #expect(errorLine.attribute(.foregroundColor, at: warningAt, effectiveRange: nil) as? NSColor == .systemOrange
                     && errorLine.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == .secondaryLabelColor,
                     "stderr lines are colored")
        let details = try #require(list.tableView(list.table, viewFor: nil, row: detailIndex) as? TaskDetailsCell)
        let titles = details.subviews.compactMap { ($0 as? NSButton)?.title }
        #expect(titles.contains("Stop") && titles.contains("Edit…") && titles.contains("Open log") && titles.contains("Show in Finder") && titles.contains("Delete…"),
                     "details offer stop, edit, log, Finder and delete: \(titles)")
        Self.layout(list, window)
        try Self.cache(list.view, name: "task-running-dark")

        // Size a fresh offscreen window around the expanded row before laying it out.
        let ticking = ProcessListController()
        let run = FixtureRun()
        ticking.scheduler = try await UITaskFixtures.scheduler(in: root.appendingPathComponent("ticker"), run: run)
        ticking.selectTab(ProcessListController.tasksTab)
        ticking.showCachedRows()
        ticking.toggleTask("sync")
        let tickerWindow = NSWindow(contentViewController: ticking)
        Self.layout(ticking, tickerWindow)
        let runningRow = try Self.taskRow(ticking, "sync")
        let runningDetails = runningRow + 1
        let visible = ticking.table.rows(in: ticking.table.visibleRect)
        #expect(NSLocationInRange(runningRow, visible) && NSLocationInRange(runningDetails, visible), "Running task and details must be visible")
        let runningCell = try #require(ticking.table.view(atColumn: 0, row: runningRow, makeIfNecessary: true) as? TaskCell)
        guard case .taskDetails(let runningModel, _) = ticking.rows[runningDetails],
              case .running(let startedAt) = runningModel.status else {
            Issue.record("the running fixture task shows running details")
            return
        }
        ticking.tickTasks(now: startedAt.addingTimeInterval(61))
        let runningStatusFrame = runningCell.statusLabel.frame
        ticking.tickTasks(now: startedAt.addingTimeInterval(3_700))
        runningCell.layoutSubtreeIfNeeded()
        #expect(runningCell.statusLabel.frame == runningStatusFrame, "the status column does not move as the elapsed time grows")
        ticking.tickTasks(now: startedAt.addingTimeInterval(61))
        #expect(runningCell.statusLabel.stringValue == "Running · 1 min 01 s"
                     && ticking.table.view(atColumn: 0, row: runningRow, makeIfNecessary: false) === runningCell,
                     "The elapsed label changes on the existing row")

        let liveCell = try #require(ticking.table.view(atColumn: 0, row: runningDetails, makeIfNecessary: true) as? TaskDetailsCell)
        let newTail = Array(repeating: "new fixture output", count: runningModel.tail.count)
        run.replaceTail(newTail)
        ticking.tickTasks()
        #expect(liveCell.subviews.contains { ($0 as? NSTextField)?.stringValue == newTail.joined(separator: "\n") }
                     && ticking.table.view(atColumn: 0, row: runningDetails, makeIfNecessary: false) === liveCell,
                     "Live output updates the existing details cell when the tail changes")
        let previousHeight = ticking.rows[runningDetails].height
        run.replaceTail(newTail + ["One more line"])
        ticking.tickTasks()
        #expect(ticking.rows[runningDetails].height == previousHeight + 14, "A new output line grows only its details row")
        ticking.stopUpdating()
        withExtendedLifetime(tickerWindow) {}

        list.activateRow(try Self.taskRow(list, "report"))
        let completedDetail = try Self.taskRow(list, "report") + 1
        try await waitUntil {
            guard case .taskDetails(let model, _) = list.rows[completedDetail] else { return false }
            return model.commandText.hasPrefix("/opt/homebrew/bin/gh") && model.logAvailable && !model.tail.isEmpty
        }
        guard case .taskDetails(let originalReport, _) = list.rows[completedDetail],
              let reportLog = originalReport.logPath else {
            Issue.record("the finished report run shows details with a log")
            return
        }
        #expect(!originalReport.tail.isEmpty)
        try Data("Changed fixture log contents\n".utf8).write(to: URL(fileURLWithPath: reportLog))
        list.tasksDidChange()
        list.tickTasks()
        guard case .taskDetails(let cachedReport, _) = list.rows[completedDetail] else {
            Issue.record("the report details row survives a redraw")
            return
        }
        #expect(cachedReport.tail == originalReport.tail, "A finished run's immutable log tail is cached across redraws")

        try await scheduler.runNow("report")
        for _ in 0..<500 {
            if await network.isWaiting { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let waitingForNetwork = await network.isWaiting
        try #require(waitingForNetwork)
        list.tasksDidChange()
        guard case .taskDetails(let pending, _) = list.rows[completedDetail] else {
            Issue.record("the pending report run keeps its details row")
            return
        }
        #expect(pending.status == .waitingForNetwork && pending.canStop && pending.tail == cachedReport.tail && pending.logPath == reportLog)
        let pendingCell = try #require(list.tableView(list.table, viewFor: nil, row: completedDetail) as? TaskDetailsCell)
        let pendingLabels = pendingCell.subviews.compactMap { $0 as? NSTextField }.filter { !$0.isHidden }.map(\.stringValue)
        #expect(pendingLabels.contains("Output of the last run") && !pendingLabels.contains("Output (live)"),
                     "A pending run labels the displayed output and log as belonging to the previous run")
        try await scheduler.stop("report")
        await network.release()

        list.activateRow(try Self.taskRow(list, "backup"))
        #expect(list.rows.filter { if case .taskDetails = $0 { return true }; return false }.count == 1, "only one task expands at a time")
        let backupDetail = try Self.taskRow(list, "backup") + 1
        try await waitUntil {
            guard case .taskDetails(let model, _) = list.rows[backupDetail] else { return false }
            return model.commandText.hasPrefix("/usr/bin/rsync")
        }
        guard case .taskDetails(let backupModel, _) = list.rows[backupDetail] else {
            Issue.record("the expanded backup task shows its details")
            return
        }
        let fields = TaskDetailsCell.fieldValues(backupModel)
        #expect(fields.contains { $0.title == "Last run" && $0.value.contains("Failed: exit 23") && $0.value.contains("not mounted") }, "last result with exit code and summary")
        #expect(fields.contains { $0.title == "Command" && $0.value.hasPrefix("/usr/bin/rsync -a") }, "command shows the exact argv")
        #expect(fields.contains { $0.title == "PATH" && $0.value.hasPrefix("default") && $0.toolTip.contains("/opt/homebrew/sbin") }
                     && fields.contains { $0.title == "Folder" && $0.mono }, "default PATH is collapsed with its full value in the tooltip")
        let backupCell = try #require(list.tableView(list.table, viewFor: nil, row: backupDetail) as? TaskDetailsCell)
        let backupButtons = backupCell.subviews.compactMap { $0 as? NSButton }
        #expect(backupButtons.filter { ["Open log", "Show in Finder"].contains($0.title) }
            .allSatisfy { !$0.isEnabled && $0.toolTip?.hasPrefix("No log yet") == true }, "disabled log actions explain why")
        list.setQuery("rsync")
        #expect(list.rows.filter { if case .task = $0 { return true }; return false }.count == 1, "search filters tasks by command")
        list.setQuery("")
        let toggleRow = try Self.taskRow(list, "report")
        list.table.scrollRowToVisible(toggleRow)
        let cell = try #require(list.table.view(atColumn: 0, row: toggleRow, makeIfNecessary: true) as? TaskCell)
        let lock = storeDirectory.appendingPathComponent(".tasks.lock")
        if FileManager.default.fileExists(atPath: lock.path) { try FileManager.default.removeItem(at: lock) }
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
        cell.toggle.state = .off
        cell.toggle.sendAction(cell.toggle.action, to: cell.toggle.target)
        try await waitUntil { cell.toggle.isEnabled }
        #expect(scheduler.tasks.first { $0.id == "report" }?.enabled == true && cell.toggle.state == .on,
                     "A failed config transaction restores the displayed switch from the committed task")
        try FileManager.default.removeItem(at: lock)
        cell.toggle.state = .off
        cell.toggle.sendAction(cell.toggle.action, to: cell.toggle.target)
        try await waitUntil { cell.toggle.isEnabled && scheduler.status("report") == .disabled }
        #expect(scheduler.tasks.first { $0.id == "report" }?.enabled == false && scheduler.status("report") == .disabled, "switch disables the task")
        #expect(list.rows.contains { if case .task(let model, _) = $0 { return model.task.id == "report" && !model.task.enabled }; return false }, "row reflects it")
        withExtendedLifetime(window) {}
        Self.expectNoVisibleWindows()
    }

    /// Offscreen task-editor-dark/-light renders: what will run is visible before saving.
    @Test(arguments: [true, false])
    func editorPreviewRenders(dark: Bool) async throws {
        let root = try makeTemporaryDirectory("processes-task-ui")
        defer { try? FileManager.default.removeItem(at: root) }
        let (scheduler, _) = try await Self.fixtureScheduler(in: root)
        let editor = TaskEditorController(task: scheduler.tasks.first { $0.id == "backup" })
        let editorWindow = NSWindow(contentViewController: editor)
        editorWindow.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        editor.view.appearance = editorWindow.appearance
        editor.view.layoutSubtreeIfNeeded()
        editorWindow.setContentSize(editor.view.fittingSize)
        editor.view.layoutSubtreeIfNeeded()
        try await waitUntil { editor.preview.string.contains("[0] /usr/bin/rsync") }
        #expect(editor.preview.string.contains("[0] /usr/bin/rsync") && editor.preview.string.contains("[2] ~/Pictures/")
                     && editor.preview.string.contains("without administrator rights"), "preview lists argv: \(editor.preview.string)")
        try Self.cache(editor.view, name: dark ? "task-editor-dark" : "task-editor-light")
        withExtendedLifetime(editorWindow) {}
        Self.expectNoVisibleWindows()
    }

    /// A weekly direct form fits a short screen by scrolling; validation scrolls the error into view.
    @Test func compactEditorScrolls() async throws {
        let root = try makeTemporaryDirectory("processes-task-ui")
        defer { try? FileManager.default.removeItem(at: root) }
        let (scheduler, _) = try await Self.fixtureScheduler(in: root)
        let compactEditor = TaskEditorController(task: scheduler.tasks.first { $0.id == "backup" })
        let compactWindow = NSWindow(contentViewController: compactEditor)
        compactWindow.styleMask = [.titled, .closable]
        let visibleFrame = NSRect(x: 100, y: 45, width: 850, height: 570)
        TaskEditorWindow.fit(compactWindow, within: visibleFrame, centered: true)
        compactEditor.view.layoutSubtreeIfNeeded()
        let formScroll = try #require(compactEditor.view.subviews.compactMap { $0 as? NSScrollView }.first)
        let actions = try #require(compactEditor.view.subviews.compactMap { $0 as? NSStackView }.first)
        let actionsFrame = actions.frame
        let documentView = try #require(formScroll.documentView)
        #expect(visibleFrame.contains(compactWindow.frame) && documentView.frame.height > formScroll.contentSize.height,
                     "A weekly direct form fits a short screen by scrolling its contents")
        #expect(compactEditor.view.bounds.contains(actionsFrame) && !actionsFrame.intersects(formScroll.frame)
                     && actions.arrangedSubviews.compactMap { $0 as? NSButton }.map(\.title) == ["Cancel", "Save and Run", "Save"],
                     "Cancel, Save and Run and Save stay within the window outside the scroll view")
        try await waitUntil { compactEditor.preview.string.contains("[0] /usr/bin/rsync") }
        compactEditor.environment.string = (1...12).map { "export FIELD\($0)=example" }.joined(separator: "\n")
        compactEditor.saveTask()
        let errorsRect = compactEditor.errors.convert(compactEditor.errors.bounds, to: formScroll.documentView)
        #expect(formScroll.documentVisibleRect.intersects(errorsRect) && actions.frame == actionsFrame
                     && visibleFrame.contains(compactWindow.frame),
                     "Validation scrolls the error into view and keeps the action buttons visible")
        withExtendedLifetime(compactWindow) {}
        Self.expectNoVisibleWindows()
    }

    /// A new task's editor refuses sudo and secrets, previews long scripts in a fixed viewport, fits a large error
    /// list and rejects an oversized interval.
    @Test func newTaskEditorValidation() async throws {
        let editor = TaskEditorController(task: nil, defaultFolder: NSTemporaryDirectory())
        _ = editor.view
        editor.name.stringValue = "Check"
        editor.mode.selectedSegment = 1
        editor.script.string = "sudo echo hi"
        editor.changed()
        #expect(editor.current().validationErrors.contains { $0.contains("sudo") }, "sudo refused")
        editor.script.string = "echo hi"
        editor.environment.string = "API_TOKEN=abc"
        #expect(editor.current().validationErrors.contains { $0.contains("secret") }, "tokens refused")
        editor.environment.string = "MODE=fast"
        #expect(editor.current().validationErrors.isEmpty && editor.current().argv() == ["/bin/zsh", "-c", "echo hi"], "shell mode only when chosen")
        #expect(editor.preview.string.contains("PATH /opt/homebrew/bin"), "default PATH shown")
        let previewWindow = NSWindow(contentViewController: editor)
        previewWindow.setContentSize(editor.view.fittingSize)
        editor.view.layoutSubtreeIfNeeded()
        let shortHeight = editor.view.fittingSize.height
        let previewHeight = editor.preview.enclosingScrollView?.frame.height
        editor.script.string = String(repeating: "echo preview line\n", count: 150) + "echo preview-end"
        editor.changed()
        editor.view.layoutSubtreeIfNeeded()
        let longHeight = editor.view.fittingSize.height
        #expect(abs(longHeight - shortHeight) < 1, "the form grows from \(shortHeight) to \(longHeight) pt with a long preview")
        #expect(editor.preview.enclosingScrollView?.hasVerticalScroller == true, "the preview has a vertical scroller")
        #expect(previewHeight != nil && editor.preview.enclosingScrollView?.frame.height == previewHeight, "the preview viewport stays fixed")
        #expect(editor.preview.string.contains("echo preview-end"), "the preview includes the end of the script")
        editor.environment.string = (1...85).map { "export FIELD\($0)=example" }.joined(separator: "\n")
        editor.saveTask()
        editor.view.layoutSubtreeIfNeeded()
        #expect(editor.errors.stringValue.hasPrefix("85 problems")
                     && editor.errors.stringValue.split(separator: "\n").count == 4
                     && editor.view.fittingSize.height < longHeight + 100, "a large error list fits above the action buttons")
        withExtendedLifetime(previewWindow) {}
        editor.kind.selectItem(at: 0)
        editor.unit.selectItem(at: 1)
        editor.every.stringValue = String(Int.max)
        editor.changed()
        #expect(!editor.current().schedule.isValid, "an oversized hourly interval is rejected in preview and on save")
        Self.expectNoVisibleWindows()
    }

    /// The editor reloads an execution-input conflict and retains its error after preview resolution; a command
    /// conflict refreshes the form, and the reloaded form preserves unusual arguments, environment and CRLF pastes.
    @Test func editorConflictsAndFormSyntax() async throws {
        let root = try makeTemporaryDirectory("processes-task-ui")
        defer { try? FileManager.default.removeItem(at: root) }
        let (scheduler, storeDirectory) = try await Self.fixtureScheduler(in: root)
        let original = try #require(scheduler.tasks.first { $0.id == "backup" })
        let conflictingEditor = TaskEditorController(task: original)
        _ = conflictingEditor.view
        var closed = false
        conflictingEditor.onClose = { closed = true }
        conflictingEditor.onSave = { try await scheduler.update($0, original: $1!) }
        conflictingEditor.executable.stringValue = "/usr/bin/false"
        conflictingEditor.changed()
        try await waitUntil { conflictingEditor.preview.string.contains("/usr/bin/false") }
        _ = try TaskStore(directory: storeDirectory).modify { config in
            let index = try #require(config.tasks.firstIndex { $0.id == original.id })
            config.tasks[index].mode = .shell
            config.tasks[index].script = "echo latest"
        }
        conflictingEditor.saveTask()
        try await waitUntil { conflictingEditor.preview.string.contains("echo latest") }
        #expect(!closed && conflictingEditor.errors.stringValue == TaskScheduler.EditError.commandConflict(conflictingEditor.current()).localizedDescription
                     && conflictingEditor.current().argv() == ["/bin/zsh", "-c", "echo latest"]
                     && conflictingEditor.preview.string.contains("echo latest"), "a command conflict refreshes the form and refuses the save")
        conflictingEditor.script.string = "echo reapplied"
        conflictingEditor.saveTask()
        try await waitUntil { closed }
        #expect(closed && scheduler.tasks.first { $0.id == original.id }?.script == "echo reapplied",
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
        let conflict = executionLatest
        executionEditor.onSave = { _, _ in throw TaskScheduler.EditError.commandConflict(conflict) }
        _ = executionEditor.view
        try await waitUntil { executionEditor.preview.string.contains("[0] \(oldBin.path)/fixture-command") }
        executionEditor.arguments.string = "edited"
        executionEditor.changed()
        executionEditor.saveTask()
        try await waitUntil { executionEditor.preview.string.contains("[0] \(newBin.path)/fixture-command") }
        #expect(!executionEditorClosed && executionEditor.current() == executionLatest
                     && executionEditor.preview.string.contains("in   \(newBin.path)")
                     && executionEditor.errors.stringValue == TaskScheduler.EditError.commandConflict(executionLatest).localizedDescription,
                     "An execution-input conflict keeps the editor open and shows the refreshed PATH and folder")

        var unusual = try #require(scheduler.tasks.first { $0.id == "backup" })
        unusual.arguments = ["one\nargument", "ends", #"\e"#, ""]
        unusual.environment = ["MULTILINE": "one\r\ntwo=three\\", "MODE": "original"]
        let unusualEditor = TaskEditorController(task: unusual)
        _ = unusualEditor.view
        unusualEditor.name.stringValue = "Renamed"
        #expect(unusualEditor.current().arguments == unusual.arguments
                     && unusualEditor.current().environment == unusual.environment, "renaming preserves untouched args and env exactly")
        unusualEditor.arguments.string = unusualEditor.arguments.string.replacingOccurrences(of: "ends", with: "edited")
        unusualEditor.environment.string = unusualEditor.environment.string.replacingOccurrences(of: "MODE=original", with: "MODE=edited")
        #expect(unusualEditor.current().arguments == ["one\nargument", "edited", #"\e"#, ""]
                     && unusualEditor.current().environment == ["MULTILINE": "one\r\ntwo=three\\", "MODE": "edited"],
                     "editing one entry preserves newlines, backslashes and trailing empty arguments")
        unusualEditor.arguments.string = "one\nargument\nends"
        unusualEditor.environment.string = "MULTILINE=single"
        #expect(unusualEditor.current().arguments == ["one", "argument", "ends"]
                     && unusualEditor.current().environment == ["MULTILINE": "single"], "edited args and env still use the form syntax")

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        func paste(_ text: String, into field: NSTextView) {
            field.string = ""
            field.setSelectedRange(NSRange(location: 0, length: 0))
            pasteboard.clearContents()
            #expect(pasteboard.setString(text, forType: .string))
            #expect(field.readSelection(from: pasteboard, type: .string))
        }
        paste("first\r\n" + #"second\r\nline"# + "\r\n", into: unusualEditor.arguments)
        paste("FIRST=yes\r\n" + #"SECOND=no\r\nline"# + "\r\n", into: unusualEditor.environment)
        #expect(unusualEditor.current().arguments == ["first", "second\r\nline"]
                     && unusualEditor.current().environment == ["FIRST": "yes", "SECOND": "no\r\nline"],
                     "CRLF paste splits form lines and preserves escaped CRLF inside values")
        Self.expectNoVisibleWindows()
    }

    /// Menu bar failure dot keeps size and alignment; offscreen status-icon-task-failed render.
    @Test func statusIconFailureDot() throws {
        for color in [NSColor.black, .white, .systemOrange] {
            let plain = try #require(StatusIcon.make(color: color, sleepDisabled: false))
            for (sleep, failed) in [(false, true), (true, true), (true, false)] {
                let marked = try #require(StatusIcon.make(color: color, sleepDisabled: sleep, taskFailed: failed))
                #expect(marked.size == plain.size && marked.alignmentRect == plain.alignmentRect, "indicators never resize the icon")
            }
        }
        let icon = try #require(StatusIcon.make(color: .white, sleepDisabled: true, taskFailed: true))
        let view = NSImageView(frame: NSRect(origin: .zero, size: NSSize(width: icon.size.width * 4, height: icon.size.height * 4)))
        view.image = icon
        view.imageScaling = .scaleProportionallyUpOrDown
        view.appearance = NSAppearance(named: .darkAqua)
        let backdrop = UIBackgroundView(frame: view.frame)
        backdrop.appearance = view.appearance
        backdrop.addSubview(view)
        try Self.cache(backdrop, name: "status-icon-task-failed")
        Self.expectNoVisibleWindows()
    }
}

import AppKit
import Testing
@testable import ProcessesMenu

// The editor's power options and Keychain text area, and the details Schedule line. Offscreen, no windows.

@Suite(.serialized) @MainActor
struct TaskPowerSecretUIChecks {
    private static func releaseTask() -> TaskDefinition {
        var task = TaskDefinition(name: "Release", executable: "/usr/bin/true", workingDirectory: "/tmp", schedule: .daily(hour: 9, minute: 0))
        task.keepAwake = true
        task.keychainEnvironment = ["GH_TOKEN": KeychainRef(service: "github", account: "me")]
        return task
    }

    /// Editor power checkboxes and Keychain lines round-trip, preview references and block incomplete lines.
    @Test func editorPowerAndKeychainRoundTrip() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let task = Self.releaseTask()
        let editor = TaskEditorController(task: task)
        _ = editor.view
        #expect(editor.keepAwake.state == .on && editor.acOnly.state == .off, "the checkboxes show the task's options")
        #expect(editor.keychain.string == "GH_TOKEN=github/me", "the Keychain area lists NAME=service/account")
        expect(editor.preview.string.contains("+ GH_TOKEN=‹Keychain: github/me›"), "Will run shows the reference: \(editor.preview.string)")
        #expect(editor.current() == task, "an untouched form keeps the task")

        editor.acOnly.state = .on
        editor.keepAwake.state = .off
        editor.keychain.string = "GH_TOKEN=github/me\nNPM_TOKEN=registry.npmjs.org/ci/bot"
        editor.changed()
        let edited = editor.current()
        #expect(edited.onlyOnACPower && !edited.keepAwake, "the checkboxes edit the options")
        #expect(edited.keychainEnvironment == ["GH_TOKEN": KeychainRef(service: "github", account: "me"),
                                               "NPM_TOKEN": KeychainRef(service: "registry.npmjs.org/ci", account: "bot")],
                "the text area parses into references")
        #expect(editor.preview.string.contains("+ NPM_TOKEN=‹Keychain: registry.npmjs.org/ci/bot›"), "the preview follows the edit")

        editor.keychain.string = "GH_TOKEN=github"
        editor.changed()
        var saved: TaskDefinition?
        editor.onSave = { value, _ in saved = value }
        editor.saveTask()
        expect(saved == nil && editor.errors.stringValue.contains("Enter both a Keychain service and an account for GH_TOKEN"),
               "an incomplete line blocks saving: \(editor.errors.stringValue)")
    }

    /// Details Schedule line shows keeps awake and AC only.
    @Test func detailsScheduleLineShowsPowerOptions() async {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("processes-power-ui-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = TaskScheduler(store: TaskStore(directory: directory), launcher: FixtureLauncher(run: FixtureRun()), network: FixtureNetwork())
        await scheduler.start()
        var both = Self.releaseTask()
        both.onlyOnACPower = true
        let model = TaskRowModel(both, scheduler: scheduler, expanded: true, dateContext: .init())
        let schedule = TaskDetailsCell.fieldValues(model).first { $0.title == "Schedule" }?.value ?? ""
        expect(schedule.contains(" · keeps awake · AC only"), "the Schedule line names the power options: \(schedule)")
    }

    /// TASK-R8-4: details show the environment and Keychain references that Run now re-approval compares.
    @Test func detailsShowEnvironmentAndKeychain() async {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("processes-env-ui-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = TaskScheduler(store: TaskStore(directory: directory), launcher: FixtureLauncher(run: FixtureRun()), network: FixtureNetwork())
        await scheduler.start()
        var task = Self.releaseTask()
        task.environment = ["RELEASE_CHANNEL": "beta", "LANG": "en_US.UTF-8"]
        task.keychainEnvironment["NPM_TOKEN"] = KeychainRef(service: "npm", account: "ci")
        let fields = TaskDetailsCell.fieldValues(TaskRowModel(task, scheduler: scheduler, expanded: true, dateContext: .init()))
        let environment = fields.first { $0.title == "Environment" }
        let keychain = fields.first { $0.title == "Keychain" }
        expect(environment?.value == "LANG=en_US.UTF-8\nRELEASE_CHANNEL=beta" && environment?.mono == true,
               "Environment lists NAME=value, sorted: \(String(describing: environment))")
        expect(keychain?.value == "GH_TOKEN=‹Keychain: github/me›\nNPM_TOKEN=‹Keychain: npm/ci›",
               "Keychain lists references only: \(String(describing: keychain))")
        var plain = task
        plain.environment = [:]
        plain.keychainEnvironment = [:]
        let none = TaskDetailsCell.fieldValues(TaskRowModel(plain, scheduler: scheduler, expanded: true, dateContext: .init()))
        expect(!none.contains { $0.title == "Environment" || $0.title == "Keychain" }, "no rows when both are empty")
    }

    /// TASK-R8-4: a skip after a failure keeps the row on the failure (like Last run and the red dot); the tooltip notes the skip.
    @Test func rowStatusShowsLastAttemptAfterSkip() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("processes-status-ui-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TaskStore(directory: directory)
        try store.prepareDirectory(directory)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let task = TaskDefinition(id: "nightly", name: "Nightly", executable: "/usr/bin/true", workingDirectory: "/tmp",
                                  schedule: .interval(minutes: 600), creationID: UUID())
        try store.save(TaskConfig(tasks: [task]))
        var runtime = TaskRuntimeState(for: task, fallbackAnchor: now.addingTimeInterval(-60))
        let failure = RunRecord(id: "failed", trigger: .scheduled, startedAt: now.addingTimeInterval(-7200), duration: 3, status: .failed, exitCode: 1)
        runtime.append(failure)
        runtime.append(RunRecord(id: "skipped", slot: now.addingTimeInterval(-600), trigger: .scheduled, startedAt: now.addingTimeInterval(-600),
                                 duration: 0, status: .skipped, summary: RunRecord.batteryReason))
        try store.save(TaskStateFile(tasks: [task.id: runtime]))
        let scheduler = TaskScheduler(store: store, launcher: FixtureLauncher(run: FixtureRun()), network: FixtureNetwork(), now: { now })
        await scheduler.start()
        expect(scheduler.status(task.id) == .finished(failure), "the row status is the last attempt: \(scheduler.status(task.id))")
        let model = TaskRowModel(scheduler.tasks[0], scheduler: scheduler, expanded: false, dateContext: .init(now: now))
        let cell = TaskCell(frame: NSRect(x: 0, y: 0, width: 520, height: 28))
        cell.configure(model, expanded: false, now: now)
        expect(cell.statusLabel.stringValue.hasPrefix("Failed: exit 1") && cell.statusLabel.textColor == .systemRed,
               "the row shows the failure in red: \(cell.statusLabel.stringValue)")
        expect(cell.toolTip?.contains("Then skipped") == true && cell.toolTip?.contains(RunRecord.batteryReason) == true,
               "the tooltip notes the later skip: \(cell.toolTip ?? "")")
    }
}

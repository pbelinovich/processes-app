import AppKit

// The editor's power options and Keychain text area, and the details Schedule line. Offscreen, no windows.

@main
enum TaskPowerSecretUIChecks {
    @MainActor
    static func main() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        var task = TaskDefinition(name: "Release", executable: "/usr/bin/true", workingDirectory: "/tmp", schedule: .daily(hour: 9, minute: 0))
        task.keepAwake = true
        task.keychainEnvironment = ["GH_TOKEN": KeychainRef(service: "github", account: "me")]
        let editor = TaskEditorController(task: task)
        _ = editor.view
        precondition(editor.keepAwake.state == .on && editor.acOnly.state == .off, "the checkboxes show the task's options")
        precondition(editor.keychain.string == "GH_TOKEN=github/me", "the Keychain area lists NAME=service/account")
        precondition(editor.preview.string.contains("+ GH_TOKEN=‹Keychain: github/me›"), "Will run shows the reference: \(editor.preview.string)")
        precondition(editor.current() == task, "an untouched form keeps the task")

        editor.acOnly.state = .on
        editor.keepAwake.state = .off
        editor.keychain.string = "GH_TOKEN=github/me\nNPM_TOKEN=registry.npmjs.org/ci/bot"
        editor.changed()
        let edited = editor.current()
        precondition(edited.onlyOnACPower && !edited.keepAwake, "the checkboxes edit the options")
        precondition(edited.keychainEnvironment == ["GH_TOKEN": KeychainRef(service: "github", account: "me"),
                                                    "NPM_TOKEN": KeychainRef(service: "registry.npmjs.org/ci", account: "bot")],
                     "the text area parses into references")
        precondition(editor.preview.string.contains("+ NPM_TOKEN=‹Keychain: registry.npmjs.org/ci/bot›"), "the preview follows the edit")

        editor.keychain.string = "GH_TOKEN=github"
        editor.changed()
        var saved: TaskDefinition?
        editor.onSave = { value, _ in saved = value }
        editor.saveTask()
        precondition(saved == nil && editor.errors.stringValue.contains("Enter both a Keychain service and an account for GH_TOKEN"),
                     "an incomplete line blocks saving: \(editor.errors.stringValue)")
        print("PASS: editor power checkboxes and Keychain lines round-trip, preview references and block incomplete lines")

        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("processes-power-ui-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = TaskScheduler(store: TaskStore(directory: directory), launcher: FixtureLauncher(run: FixtureRun()), network: FixtureNetwork())
        await scheduler.start()
        var both = task
        both.onlyOnACPower = true
        let model = TaskRowModel(both, scheduler: scheduler, expanded: true, dateContext: .init())
        let schedule = TaskDetailsCell.fieldValues(model).first { $0.title == "Schedule" }?.value ?? ""
        precondition(schedule.contains(" · keeps awake · AC only"), "the Schedule line names the power options: \(schedule)")
        print("PASS: details Schedule line shows keeps awake and AC only")
    }
}

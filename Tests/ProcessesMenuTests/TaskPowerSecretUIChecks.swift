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
}

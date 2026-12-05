import AppKit

// Clicking a task notification shows the Tasks tab with that task expanded. Offscreen, nothing is launched.

struct ShowTaskLauncher: TaskLauncher {
    func launch(_ request: LaunchRequest) throws -> any RunningTask { throw LaunchFailure(message: "checks never launch") }
    func adopt(pid: pid_t, seconds: UInt64, microseconds: UInt64, timeout: TimeInterval, logURL: URL?, marker: String?) -> (any RunningTask)? { nil }
}

struct ShowTaskNetwork: NetworkWaiter { func waitForNetwork(timeout: TimeInterval) async -> Bool { true } }

@main
enum TaskNotificationUIChecks {
    @MainActor
    static func main() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("processes-show-task-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TaskStore(directory: directory)
        let scheduler = TaskScheduler(store: store, launcher: ShowTaskLauncher(), network: ShowTaskNetwork(),
                                      now: { Date(timeIntervalSince1970: 1_800_000_000) })
        await scheduler.start()
        for (id, name) in [("first", "First"), ("second", "Second")] {
            var task = TaskDefinition(name: name, executable: "/bin/echo", workingDirectory: "/tmp", schedule: .interval(minutes: 60))
            task.id = id
            try await scheduler.add(task)
        }
        let list = ProcessListController()
        list.scheduler = scheduler
        list.showCachedRows()
        defer { list.stopUpdating() }
        list.setQuery("First")
        precondition(list.tabs.selectedSegment != ProcessListController.tasksTab)

        list.showTask("second")
        func expandedIDs() -> [String] {
            list.rows.compactMap { if case .task(let model, true) = $0 { model.task.id } else { nil } }
        }
        precondition(list.tabs.selectedSegment == ProcessListController.tasksTab, "the Tasks tab is selected")
        precondition(expandedIDs() == ["second"], "the notified task is expanded and not hidden by the search: \(expandedIDs())")
        precondition(list.rows.contains { if case .taskDetails = $0 { true } else { false } }, "its details are shown")

        list.showTask("removed")
        precondition(expandedIDs() == ["second"], "an unknown task leaves the expansion unchanged")
        list.showTask(nil)
        precondition(list.tabs.selectedSegment == ProcessListController.tasksTab, "a summary notification opens the Tasks tab")
        print("PASS: a clicked task notification opens the Tasks tab with that task expanded")
    }
}

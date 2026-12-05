import Foundation
import UserNotifications

// macOS notifications for the final failed attempt of a task (after its retries) and for a task that succeeds
// again after an announced failure.

struct TaskNotification: Equatable, Sendable {
    static let taskIDKey = "taskID"

    /// One identifier per attempt, so a repeated delivery replaces instead of stacking.
    var identifier: String
    var title: String
    var body: String
    /// The task to show when the notification is clicked; nil for a summary of several tasks.
    var taskID: String?
}

@MainActor
protocol TaskNotifier: AnyObject {
    func deliver(_ notification: TaskNotification)
}

/// The global “Notify about failed tasks” preference (on unless turned off).
enum TaskNotificationSetting {
    static let key = "notifyAboutFailedTasks"

    static func isEnabled(_ defaults: UserDefaults = .standard) -> Bool { defaults.object(forKey: key) as? Bool ?? true }
    static func set(_ enabled: Bool, _ defaults: UserDefaults = .standard) { defaults.set(enabled, forKey: key) }
}

/// Compares published scheduler state with the previous one and reports attempts that finished since.
/// Results are collected briefly so many failures at once (for example after wake) become one summary.
@MainActor
final class TaskNotificationMonitor {
    enum Event: Equatable {
        case failed(taskID: String, name: String, record: RunRecord)
        case recovered(taskID: String, name: String, record: RunRecord)
    }

    /// More distinct tasks than this in one batch produce a single summary notification.
    static let summaryThreshold = 3
    static let coalescingDelay: Duration = .seconds(2)

    private struct Seen {
        var creationID: UUID?
        var runIDs: Set<String>
        /// Failures whose notification waits for the retry planned after them.
        var held: Set<String> = []
        /// Failures never announced: a retry or a newer attempt followed them.
        var silenced: Set<String> = []
    }

    private let notifier: any TaskNotifier
    private let isEnabled: () -> Bool
    private let scheduleFlush: (@escaping @MainActor () -> Void) -> Void
    /// nil until the first state is observed: older history is never announced.
    private var seen: [String: Seen]?
    private(set) var pending: [Event] = []

    init(notifier: any TaskNotifier, isEnabled: @escaping () -> Bool = { TaskNotificationSetting.isEnabled() },
         scheduleFlush: @escaping (@escaping @MainActor () -> Void) -> Void = { flush in
             Task { @MainActor in
                 try? await Task.sleep(for: TaskNotificationMonitor.coalescingDelay)
                 flush()
             }
         }) {
        self.notifier = notifier
        self.isEnabled = isEnabled
        self.scheduleFlush = scheduleFlush
    }

    func update(from scheduler: TaskScheduler) {
        update(config: scheduler.config, state: scheduler.state, recovered: scheduler.recoveredRunIDs,
               stoppedByUser: scheduler.wasStoppedByUser)
    }

    /// `recovered` are runs closed as Interrupted at startup: announced even though no earlier state was seen.
    /// A failure followed by a retry is held back: only the last failure of a retry chain is announced
    /// (when no retry follows it, or when the pending retry is dropped without running). A success
    /// reports “back to normal” only after a failure that was announced.
    func update(config: TaskConfig, state: TaskStateFile, recovered: Set<String>, stoppedByUser: (String) -> Bool) {
        var next: [String: Seen] = [:]
        var events: [Event] = []
        for task in config.tasks {
            guard let runtime = state.tasks[task.id], runtime.creationID == task.creationID else { continue }
            let history = runtime.history
            let ids = Set(history.map(\.id))
            let earlier = seen?[task.id].flatMap { $0.creationID == task.creationID ? $0 : nil }
            var current = Seen(creationID: task.creationID, runIDs: ids, held: [],
                               silenced: (earlier?.silenced ?? []).intersection(ids))
            let retryAhead = runtime.pendingRetry != nil || runtime.current?.trigger == .retry
            /// The first attempt after `index` (skips do not count).
            func attempt(after index: Int) -> RunRecord? { history[(index + 1)...].first { $0.status != .skipped } }
            /// A retry ran after the failure at `index`, so that failure was not the end of its chain.
            func chainContinued(after index: Int) -> Bool {
                guard let following = attempt(after: index) else { return false }
                return following.trigger == .retry && following.status != .stopped
            }
            /// nil: announce now; otherwise whether the failure is held (a retry is still ahead) or silenced.
            func deferral(of index: Int) -> Bool? {
                if chainContinued(after: index) { return false }
                if let following = attempt(after: index) {
                    // A newer attempt (Run now, a regular slot) reports for itself; a retry the person stopped too.
                    return following.trigger != .retry || stoppedByUser(following.id) ? false : nil
                }
                return retryAhead ? true : nil
            }
            func record(_ index: Int) {
                let record = history[index]
                switch deferral(of: index) {
                case true?: current.held.insert(record.id)
                case false?: current.silenced.insert(record.id)
                case nil: events.append(.failed(taskID: task.id, name: task.name, record: record))
                }
            }
            // Failures held by the previous update: still waiting, silenced or announced now.
            for (index, item) in history.enumerated() where earlier?.held.contains(item.id) == true { record(index) }
            for (index, item) in history.enumerated() {
                let isNew = earlier.map { !$0.runIDs.contains(item.id) } ?? recovered.contains(item.id)
                guard isNew else { continue }
                if item.status.isFailure {
                    if !stoppedByUser(item.id) { record(index) }
                } else if item.status == .succeeded,
                          let failureIndex = history[..<index].lastIndex(where: { $0.status != .skipped && $0.status != .stopped }),
                          history[failureIndex].status.isFailure, !stoppedByUser(history[failureIndex].id),
                          !current.silenced.contains(history[failureIndex].id), !current.held.contains(history[failureIndex].id),
                          !chainContinued(after: failureIndex) {
                    events.append(.recovered(taskID: task.id, name: task.name, record: item))
                }
            }
            next[task.id] = current
        }
        seen = next
        guard !events.isEmpty, isEnabled() else { return }
        let wasEmpty = pending.isEmpty
        pending += events
        if wasEmpty { scheduleFlush { [weak self] in self?.flush() } }
    }

    func flush() {
        let events = pending
        pending = []
        guard !events.isEmpty, isEnabled() else { return }
        for notification in Self.notifications(for: events) { notifier.deliver(notification) }
    }

    static func notifications(for events: [Event]) -> [TaskNotification] {
        var failures: [(String, String, RunRecord)] = []
        var recoveries: [(String, String, RunRecord)] = []
        for event in events {
            switch event {
            case .failed(let id, let name, let record): failures.append((id, name, record))
            case .recovered(let id, let name, let record): recoveries.append((id, name, record))
            }
        }
        func names(_ items: [(String, String, RunRecord)]) -> [String] {
            var ids: Set<String> = []
            return items.compactMap { ids.insert($0.0).inserted ? $0.1 : nil }
        }
        var result: [TaskNotification] = []
        let failedNames = names(failures)
        if failedNames.count > summaryThreshold {
            result.append(TaskNotification(identifier: "task-failures-\(failures[0].2.id)", title: "\(failedNames.count) tasks failed",
                                           body: failedNames.joined(separator: ", "), taskID: nil))
        } else {
            for (id, name, record) in failures {
                let afterRetries = record.retry.map { " after \($0.number) \($0.number == 1 ? "retry" : "retries")" } ?? ""
                let body = record.resultLabel + afterRetries + (record.summary.map { "\n" + $0 } ?? "")
                result.append(TaskNotification(identifier: "task-run-\(record.id)", title: name, body: body, taskID: id))
            }
        }
        let recoveredNames = names(recoveries)
        if recoveredNames.count > summaryThreshold {
            result.append(TaskNotification(identifier: "task-recoveries-\(recoveries[0].2.id)",
                                           title: "\(recoveredNames.count) tasks are back to normal",
                                           body: recoveredNames.joined(separator: ", "), taskID: nil))
        } else {
            for (id, name, record) in recoveries {
                let body = "\(name) is back to normal." + (record.summary.map { "\n" + $0 } ?? "")
                result.append(TaskNotification(identifier: "task-run-\(record.id)", title: name, body: body, taskID: id))
            }
        }
        return result
    }
}

/// Posts through the Notification Center. Only available inside the app bundle: UNUserNotificationCenter
/// cannot be used by a bare executable (checks, `swift run`), so `init` returns nil there.
@MainActor
final class SystemTaskNotifier: NSObject, TaskNotifier, UNUserNotificationCenterDelegate {
    static var isAvailable: Bool {
        Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app"
    }

    private let onOpen: @MainActor (String?) -> Void

    init?(onOpen: @escaping @MainActor (String?) -> Void) {
        guard Self.isAvailable else { return nil }
        self.onOpen = onOpen
        super.init()
        // Setting the delegate asks for nothing; permission is requested with the first notification.
        UNUserNotificationCenter.current().delegate = self
    }

    func deliver(_ notification: TaskNotification) {
        // After the first answer this returns the current decision without asking again.
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = notification.title
            content.body = notification.body
            content.sound = .default
            if let taskID = notification.taskID { content.userInfo = [TaskNotification.taskIDKey: taskID] }
            let request = UNNotificationRequest(identifier: notification.identifier, content: content, trigger: nil)
            UNUserNotificationCenter.current().add(request)
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let opened = response.actionIdentifier == UNNotificationDefaultActionIdentifier
        let taskID = response.notification.request.content.userInfo[TaskNotification.taskIDKey] as? String
        completionHandler()
        guard opened else { return }
        Task { @MainActor in self.onOpen(taskID) }
    }
}

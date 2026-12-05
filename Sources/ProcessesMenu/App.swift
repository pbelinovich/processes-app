import AppKit
import IOKit.ps
import OSLog
import ServiceManagement

#if !PROCESS_UI_CHECKS
@main
enum ProcessesMenuApp {
    static func main() {
        let store = TaskStore.standard
        if TaskCLI.isInvocation(CommandLine.arguments) {
            let result = TaskCLI.run(CommandLine.arguments, environment: TaskCLI.Environment(
                store: store,
                isAppRunning: { store.hasScheduler },
                post: { name, scope, userInfo in
                    DistributedNotificationCenter.default().postNotificationName(
                        .init(name), object: scope, userInfo: userInfo, deliverImmediately: true)
                }))
            if result.code == 0 { print(result.output) } else { fputs(result.output + "\n", stderr) }
            exit(result.code)
        }
        if CommandLine.arguments.dropFirst().elementsEqual(["--enable-login-item"]) {
            do {
                try SMAppService.mainApp.register()
                guard SMAppService.mainApp.status == .enabled else {
                    fputs("Allow launch at login in System Settings → General → Login Items.\n", stderr)
                    exit(1)
                }
                print("Launch at login enabled: \(Bundle.main.bundleURL.path)")
                return
            } catch {
                fputs("Could not enable launch at login: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }
        let app = NSApplication.shared
        let delegate = AppDelegate(store: store)
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
        withExtendedLifetime(delegate) {}
    }
}
#endif

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var item: NSStatusItem!
    private let popover = NSPopover()
    private let controller = ProcessListController()
    private var leftoverCount = 0
    private var sleepDisabled: Bool?
    private var appearanceObservation: NSKeyValueObservation?
    private var localEventMonitor: Any?
    private var globalEventMonitor: Any?
    private let quickMenu = NSMenu()
    private let quickSleepItem = NSMenuItem(title: "Keep Mac awake", action: nil, keyEquivalent: "")
    private var quickMenuTask: Task<Void, Never>?
    private var powerSourceNotification: CFRunLoopSource?
    private let quickLoginItem = NSMenuItem(title: "Open at Login", action: nil, keyEquivalent: "")
    private let quickNotifyItem = NSMenuItem(title: "Notify about failed tasks", action: nil, keyEquivalent: "")
    /// Fixed items at the top of the right-click menu; the rest is rebuilt each time it opens.
    private let quickMenuFixedItems = 3
    private var notifier: SystemTaskNotifier?
    private var notificationMonitor: TaskNotificationMonitor?
    private let scheduler: TaskScheduler
    private var taskTimer: DispatchSourceTimer?
    private var failedTasks: [String] = []
    private var systemObservers: [NSObjectProtocol] = []
    /// Inputs of the last drawn button. Assigning an image or title makes the status item
    /// re-render its replicants, which re-announces effectiveAppearance; redrawing on every
    /// announcement kept one core busy forever.
    private var drawnButtonState: ButtonState?

    init(store: TaskStore = .standard) {
        scheduler = TaskScheduler(store: store)
        super.init()
        // Registered early so a click on a notification that launched the app is delivered.
        notifier = SystemTaskNotifier { [weak self] taskID in self?.showTask(taskID) }
        notificationMonitor = notifier.map { TaskNotificationMonitor(notifier: $0) }
    }

    struct ButtonState: Equatable {
        var dark: Bool
        var leftoverCount: Int
        var sleepDisabled: Bool?
        var taskFailed: Bool

        var color: NSColor { leftoverCount > 0 ? .systemOrange : dark ? .white : .black }
    }

    /// Status bars ignore contentTintColor for template symbols once the button has a title,
    /// so the icon and count are pre-colored for the menu bar's current light or dark appearance.
    private func updateButton() {
        guard let button = item?.button else { return }
        let dark = button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let state = ButtonState(dark: dark, leftoverCount: leftoverCount, sleepDisabled: sleepDisabled, taskFailed: !failedTasks.isEmpty)
        renderButton(button, state: state, failedTaskNames: failedTasks)
    }

    func renderButton(_ button: NSButton, state: ButtonState, failedTaskNames: [String]) {
        if state != drawnButtonState {
            let previous = drawnButtonState
            drawnButtonState = state
            if previous?.color != state.color || (previous?.sleepDisabled == true) != (state.sleepDisabled == true)
                || previous?.taskFailed != state.taskFailed {
                button.image = StatusIcon.make(color: state.color, sleepDisabled: state.sleepDisabled == true, taskFailed: state.taskFailed)
            }
            if previous?.leftoverCount != state.leftoverCount {
                button.attributedTitle = NSAttributedString(string: state.leftoverCount > 0 ? " \(state.leftoverCount)" : "", attributes: [
                    .foregroundColor: state.color,
                    .font: NSFont.menuBarFont(ofSize: 0)
                ])
            }
        }
        let tasks = state.leftoverCount > 0 ? "Left behind by agents: \(state.leftoverCount)" : "Processes · no processes left behind by agents"
        let sleep = state.sleepDisabled.map { $0 ? "Mac sleep disabled" : "Normal Mac sleep" } ?? "Sleep status unknown"
        let failures = failedTaskNames.isEmpty ? "" : "\nTask failed: " + failedTaskNames.joined(separator: ", ")
        let tooltip = tasks + "\n" + sleep + failures
        if button.toolTip != tooltip {
            button.toolTip = tooltip
            button.setAccessibilityLabel(tooltip)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { [weak self] in
            guard let self else { return }
            do {
                guard let scope = try await scheduler.acquireOwnership() else {
                    FileHandle.standardError.write(Data("Processes is already running for this support directory.\n".utf8))
                    NSApp.terminate(nil)
                    return
                }
                await finishLaunching(taskScope: scope)
            } catch {
                FileHandle.standardError.write(Data("Could not lock the Processes support directory: \(error.localizedDescription)\n".utf8))
                exit(1)
            }
        }
    }

    private func finishLaunching(taskScope: String) async {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.imagePosition = .imageLeading
        appearanceObservation = item.button?.observe(\.effectiveAppearance) { [weak self] _, _ in
            Task { @MainActor in self?.updateButton() }
        }
        updateButton()
        item.button?.target = self
        item.button?.action = #selector(toggle)
        item.button?.sendAction(on: [.leftMouseDown, .rightMouseUp])
        quickMenu.autoenablesItems = false
        quickSleepItem.target = self
        quickSleepItem.action = #selector(toggleSleepFromMenu)
        quickSleepItem.isEnabled = false
        quickMenu.addItem(quickSleepItem)
        quickLoginItem.target = self
        quickLoginItem.action = #selector(toggleLoginItem)
        quickMenu.addItem(quickLoginItem)
        quickNotifyItem.target = self
        quickNotifyItem.action = #selector(toggleTaskNotifications)
        quickMenu.addItem(quickNotifyItem)
        // Handle left clicks on mouse-down and own dismissal, so closing the
        // popover cannot turn the same click into another open on mouse-up.
        popover.behavior = .applicationDefined
        popover.contentViewController = controller
        popover.delegate = self
        controller.onSnapshot = { [weak self] snapshot in
            let count = snapshot.leftoverCount
            self?.leftoverCount = count
            self?.updateButton()
        }
        controller.onSleepState = { [weak self] disabled in
            self?.sleepDisabled = disabled
            self?.quickSleepItem.state = disabled == true ? .on : .off
            self?.quickSleepItem.isEnabled = disabled != nil
            self?.updateButton()
        }
        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]) { [weak self] event in
            let consumed = MainActor.assumeIsolated {
                guard let self, self.popover.isShown else { return false }
                if event.type == .keyDown {
                    if event.keyCode == 53 { self.popover.performClose(nil); return true }
                } else if !self.isInsidePopoverOrButton(event) {
                    self.popover.performClose(nil)
                }
                return false
            }
            return consumed ? nil : event
        }
        globalEventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.popover.isShown else { return }
                // On newer macOS the system can route menu-bar events through another
                // process. The status button still owns toggling clicks in its bounds.
                if self.isOverStatusButton { return }
                self.popover.performClose(nil)
            }
        }
        if let source = IOPSCreateLimitedPowerNotification({ context in
            guard let context else { return }
            MainActor.assumeIsolated {
                Unmanaged<AppDelegate>.fromOpaque(context).takeUnretainedValue()
                    .controller.powerSourceDidChange()
            }
        }, Unmanaged.passUnretained(self).toOpaque())?.takeRetainedValue() {
            powerSourceNotification = source
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        }
        controller.startBackgroundUpdating()
        await startTasks(scope: taskScope)
    }

    // MARK: Background tasks

    private func startTasks(scope: String) async {
        controller.scheduler = scheduler
        controller.loginItemEnabled = { SMAppService.mainApp.status == .enabled }
        controller.onSetLoginItem = { [weak self] enabled in self?.setLoginItem(enabled) }
        controller.onOpenWindow = { [weak self] in self?.popover.performClose(nil) }
        scheduler.armTimer = { [weak self] date in self?.armTaskTimer(date) }
        scheduler.onChange = { [weak self] in
            guard let self else { return }
            controller.tasksDidChange()
            let failed = scheduler.failedTaskNames
            if failed != failedTasks { failedTasks = failed; updateButton() }
            notificationMonitor?.update(from: scheduler)
        }
        // Wall-clock timers already fire after sleep; these cover wake, clock and time zone changes explicitly.
        let workspace = NSWorkspace.shared.notificationCenter
        systemObservers.append(workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.scheduler.evaluate(retryState: true) }
        })
        for name in [Notification.Name.NSSystemClockDidChange, .NSSystemTimeZoneDidChange] {
            systemObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    NSTimeZone.resetSystemTimeZone()
                    await self?.scheduler.evaluate(retryState: true)
                }
            })
        }
        // The command line (and agents using it) edit tasks.json under a lock, then ask the app to reload or run.
        let distributed = DistributedNotificationCenter.default()
        systemObservers.append(distributed.addObserver(forName: .init(TaskCLI.changedNotification), object: scope, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.scheduler.reloadFromDisk() }
        })
        systemObservers.append(distributed.addObserver(forName: .init(TaskCLI.runNotification), object: scope, queue: .main) { [weak self] note in
            let request = TaskCLI.RunRequest(userInfo: note.userInfo)
            let taskID = request?.id ?? TaskCLI.RunRequest.taskID(in: note.userInfo)
            Task { @MainActor in await self?.receiveCLIRun(request, taskID: taskID) }
        })
        await scheduler.start(watchingConfig: true)
    }

    private func receiveCLIRun(_ request: TaskCLI.RunRequest?, taskID: String?) async {
        let token = taskID.map { controller.beginCLIRunRequest(for: $0) }
        let reason: String?
        if let request {
            do {
                try await scheduler.runFromCLI(request)
                reason = nil
            } catch {
                reason = error.localizedDescription
            }
        } else {
            reason = "The request did not identify a task generation. Retry with the current Processes CLI."
        }
        if let reason {
            Logger(subsystem: "local.processes.menubar", category: "TaskCLI").notice("CLI run rejected: \(reason, privacy: .private)")
        }
        if let taskID, let token {
            controller.finishCLIRunRequest(for: taskID, token: token, rejection: reason)
        }
    }

    /// One wall-clock timer for the nearest slot; DispatchWallTime keeps counting while the Mac sleeps.
    private func armTaskTimer(_ date: Date?) {
        taskTimer?.cancel()
        taskTimer = nil
        guard let date, date.isTaskTimestamp else { return }
        let fire = date.timeIntervalSince1970 + 0.5
        guard fire > Date().timeIntervalSince1970 else {
            Task { @MainActor [weak self] in await self?.scheduler.evaluate() }
            return
        }
        let deadline = DispatchWallTime(timespec: timespec(tv_sec: Int(fire), tv_nsec: Int((fire - floor(fire)) * 1_000_000_000)))
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(wallDeadline: deadline, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in Task { @MainActor in await self?.scheduler.evaluate() } }
        timer.resume()
        taskTimer = timer
    }

    @objc private func toggleTaskNotifications() {
        let enabled = !TaskNotificationSetting.isEnabled()
        TaskNotificationSetting.set(enabled)
        quickNotifyItem.state = enabled ? .on : .off
    }

    /// Opens the popover on the Tasks tab with this task expanded (nil: just the tab), e.g. from a notification.
    private func showTask(_ taskID: String?) {
        guard let button = item?.button else { return }
        if !popover.isShown {
            NSApp.activate(ignoringOtherApps: true)
            popover.contentSize = ProcessListController.panelSize
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            controller.startUpdating()
        }
        controller.showTask(taskID)
    }

    @objc private func toggleLoginItem() {
        setLoginItem(SMAppService.mainApp.status != .enabled)
    }

    private func setLoginItem(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            if enabled && SMAppService.mainApp.status == .requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = enabled ? "Could not open Processes at login" : "Could not stop opening at login"
            alert.informativeText = error.localizedDescription + "\nYou can change this in System Settings → General → Login Items."
            alert.addButton(withTitle: "OK")
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
        quickLoginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        controller.refreshLoginItemState()
        controller.tasksDidChange()
    }

    private func isInsidePopoverOrButton(_ event: NSEvent) -> Bool {
        if controller.isViewLoaded, let window = controller.view.window, event.window === window { return true }
        return isOverStatusButton
    }

    private var isOverStatusButton: Bool {
        guard let button = item?.button, let window = button.window else { return false }
        return window.convertToScreen(button.convert(button.bounds, to: nil)).contains(NSEvent.mouseLocation)
    }

    func applicationDidResignActive(_ notification: Notification) {
        // Clicking the menu bar can deactivate the app before the button action.
        // Keep the popover open until that action handles the same click.
        if isOverStatusButton && NSEvent.pressedMouseButtons != 0 { return }
        popover.performClose(nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        scheduler.stopWatchingConfig()
        scheduler.releasePowerAssertions()
        if let powerSourceNotification { CFRunLoopSourceInvalidate(powerSourceNotification) }
        if let localEventMonitor { NSEvent.removeMonitor(localEventMonitor) }
        if let globalEventMonitor { NSEvent.removeMonitor(globalEventMonitor) }
        systemObservers.forEach {
            NotificationCenter.default.removeObserver($0)
            NSWorkspace.shared.notificationCenter.removeObserver($0)
            DistributedNotificationCenter.default().removeObserver($0)
        }
    }

    @objc private func toggle() {
        if let event = NSApp.currentEvent,
           event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            showQuickMenu()
            return
        }
        if popover.isShown { popover.performClose(nil) }
        else if let button = item.button {
            NSApp.activate(ignoringOtherApps: true)
            popover.contentSize = ProcessListController.panelSize
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            controller.startUpdating()
        }
    }

    private func showQuickMenu() {
        guard quickMenuTask == nil else { return }
        popover.performClose(nil)
        quickMenuTask = Task { [weak self] in
            guard let self else { return }
            let systemSample = controller.systemSample()
            await controller.prepareSleepMenu()
            let information = await systemSample.value
            defer { quickMenuTask = nil }
            guard let button = item.button else { return }
            quickSleepItem.isEnabled = controller.preventSleep.isEnabled
            quickLoginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
            quickNotifyItem.state = TaskNotificationSetting.isEnabled() ? .on : .off
            while quickMenu.items.count > quickMenuFixedItems { quickMenu.removeItem(at: quickMenuFixedItems) }
            quickMenu.addItem(.separator())
            let version = ProcessInfo.processInfo.operatingSystemVersion
            let heading = NSMenuItem(title: "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)", action: nil, keyEquivalent: "")
            heading.isEnabled = false
            quickMenu.addItem(heading)
            for row in information.menuRows {
                let menuItem = NSMenuItem(title: row.title, action: nil, keyEquivalent: "")
                menuItem.image = NSImage(systemSymbolName: row.symbol, accessibilityDescription: nil)
                menuItem.isEnabled = false
                quickMenu.addItem(menuItem)
            }
            quickMenu.addItem(.separator())
            let quitItem = NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
            quitItem.target = NSApp
            quickMenu.addItem(quitItem)
            // Let the status item place its menu below the menu bar. Positioning a
            // standalone popup in the button's coordinates can clip its first row
            // at the screen edge and introduce scrolling even for this short menu.
            item.menu = quickMenu
            defer { item.menu = nil }
            button.performClick(nil)
        }
    }

    @objc private func toggleSleepFromMenu() {
        Task { [weak self] in
            guard let self else { return }
            // Serialize with any background state read started while the menu tracked.
            await controller.prepareSleepMenu()
            guard controller.preventSleep.isEnabled else {
                showSleepError("Could not read the sleep setting. Try again.")
                return
            }
            controller.setPreventSleepDisabled(controller.preventSleep.state != .on) { [weak self] message in
                self?.showSleepError(message)
            }
        }
    }

    private func showSleepError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Could not change the sleep setting"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    func popoverDidClose(_ notification: Notification) { controller.stopUpdating() }
}

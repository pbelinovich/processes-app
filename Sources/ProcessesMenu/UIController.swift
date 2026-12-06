import AppKit

/// Table rows preserve process identity across refreshes; actions capture the represented item.
@MainActor
enum ProcessRow {
    case leftovers(Int, canStop: Bool)
    case session(AgentSession, Bool, Bool, age: String)
    case process(AttributedProcess, leftover: Bool, stopping: Bool)
    case details(AttributedProcess, Bool)
    case message(String)
    case other(Int, Bool)
    case gap
    case notice(String, String?, () -> Void)
    case taskSection(Int)
    case task(TaskRowModel, Bool)
    case taskDetails(TaskRowModel, Bool)

    enum Identity: Equatable {
        case leftovers, session(String), process(pid_t), details(pid_t), message, other, gap
        case notice(String, String?), taskSection, task(String), taskDetails(String)
    }

    var identity: Identity {
        switch self {
        case .leftovers: .leftovers
        case .session(let session, _, _, _): .session(session.id)
        case .process(let item, _, _): .process(item.id)
        case .details(let item, _): .details(item.id)
        case .message: .message
        case .other: .other
        case .gap: .gap
        case .notice(let text, let button, _): .notice(text, button)
        case .taskSection: .taskSection
        case .task(let model, _): .task(model.task.id)
        case .taskDetails(let model, _): .taskDetails(model.task.id)
        }
    }

    /// Identities have already been matched. Preserve rows whose presentation and actions are unchanged.
    func hasSameContent(as other: Self) -> Bool {
        switch (self, other) {
        case (.leftovers(let lhs, let lhsCanStop), .leftovers(let rhs, let rhsCanStop)):
            lhs == rhs && lhsCanStop == rhsCanStop
        case (.taskSection(let lhs), .taskSection(let rhs)):
            lhs == rhs
        case (.message(let lhs), .message(let rhs)):
            lhs == rhs
        case (.other(let lhsCount, let lhsExpanded), .other(let rhsCount, let rhsExpanded)):
            lhsCount == rhsCount && lhsExpanded == rhsExpanded
        case (.gap, .gap), (.notice, .notice):
            true
        case (.session(let lhs, let lhsExpanded, let lhsLeftover, let lhsAge),
              .session(let rhs, let rhsExpanded, let rhsLeftover, let rhsAge)):
            lhsExpanded == rhsExpanded && lhsLeftover == rhsLeftover && lhsAge == rhsAge &&
                lhs.kind == rhs.kind && lhs.uiProjectName == rhs.uiProjectName &&
                (lhs.state == .active) == (rhs.state == .active) && lhs.state.uiSuffix == rhs.state.uiSuffix &&
                lhs.processes.contains { $0.depth == 0 } == rhs.processes.contains { $0.depth == 0 } &&
                Self.sameEntries(lhs.uiMCPProcesses.map(\.entry), rhs.uiMCPProcesses.map(\.entry), descriptions: true)
        case (.process(let lhs, let lhsLeftover, let lhsStopping), .process(let rhs, let rhsLeftover, let rhsStopping)):
            lhsLeftover == rhsLeftover && lhsStopping == rhsStopping && lhs.role == rhs.role &&
                lhs.entry.name == rhs.entry.name && lhs.entry.command == rhs.entry.command &&
                lhs.entry.listeningPorts == rhs.entry.listeningPorts &&
                (lhs.entry.residentBytes == rhs.entry.residentBytes || lhs.entry.memoryLabel == rhs.entry.memoryLabel) &&
                Self.sameEntries(lhs.tree, rhs.tree)
        case (.details(let lhs, let lhsFull), .details(let rhs, let rhsFull)):
            lhsFull == rhsFull && lhs.entry.command == rhs.entry.command &&
                lhs.entry.workingDirectory == rhs.entry.workingDirectory &&
                lhs.entry.listeningPorts == rhs.entry.listeningPorts &&
                Self.sameEntries(lhs.tree, rhs.tree, descriptions: true)
        case (.task(let lhs, let lhsExpanded), .task(let rhs, let rhsExpanded)):
            lhsExpanded == rhsExpanded && lhs.task == rhs.task && lhs.status == rhs.status &&
                lhs.nextRun == rhs.nextRun && lhs.pendingRetry == rhs.pendingRetry && lhs.lastAttempt?.summary == rhs.lastAttempt?.summary &&
                lhs.dateContext == rhs.dateContext
        case (.taskDetails(let lhs, let lhsFull), .taskDetails(let rhs, let rhsFull)):
            lhsFull == rhsFull && lhs == rhs
        default: false
        }
    }

    private static func sameEntries(_ lhs: [ProcessEntry], _ rhs: [ProcessEntry], descriptions: Bool = false) -> Bool {
        lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { old, new in
            ProcessBirth(old) == ProcessBirth(new) && old.parentPID == new.parentPID &&
                (!descriptions || (old.name == new.name && old.command == new.command))
        }
    }

    var height: CGFloat {
        switch self {
        case .leftovers: 30
        case .session, .other: 28
        case .process: 24
        case .details(let item, let full): InlineDetailsCell.height(for: item, fullCommand: full)
        case .message: 26
        case .gap: 4
        case .notice: 30
        case .taskSection: 30
        case .task: 28
        case .taskDetails(let model, let full): TaskDetailsCell.height(for: model, fullHistory: full)
        }
    }

}

private struct ProcessBirth: Hashable {
    let pid: pid_t
    let uid: uid_t
    let seconds: UInt64
    let microseconds: UInt64

    init(_ entry: ProcessEntry) {
        pid = entry.pid
        uid = entry.uid
        seconds = entry.startedSeconds
        microseconds = entry.startedMicroseconds
    }
}

@MainActor
final class ProcessListController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    let search = NSSearchField()
    let table = NSTableView()
    let tabs = PointerSegmentedControl(labels: ["Agents", "All processes", "Tasks"], trackingMode: .selectOne, target: nil, action: nil)
    static let panelSize = NSSize(width: 560, height: 560)
    static let tasksTab = 2
    /// Background tasks; nil until the app attaches one (checks attach a fixture scheduler).
    var scheduler: TaskScheduler?
    /// Whether the app opens at login (missed tasks only catch up while the app runs).
    var loginItemEnabled: () -> Bool = { true }
    /// Turns opening at login on or off; the checkbox then re-reads loginItemEnabled().
    var onSetLoginItem: ((Bool) -> Void)?
    let openAtLogin = PointerButton(checkboxWithTitle: "Open at login", target: nil, action: nil)
    /// Called before a separate window (task editor) opens, so the popover can step aside.
    var onOpenWindow: (() -> Void)?
    private let editorWindow = TaskEditorWindow()
    private var expandedTask: String?
    private let taskPreview = TaskPreviewResolver()
    private let taskDateContext: () -> TaskRowModel.DateContext
    private var renderedTaskDates: TaskRowModel.DateContext?
    private var fullTaskHistory = false
    /// Status column width shared by the task rows; set on every rebuild.
    private var taskStatusWidth = TaskCell.maxStatusWidth
    private var taskTicker: Timer?
    private struct TaskLogLookup: Equatable {
        let taskID: String
        let reference: TaskRowModel.LogReference
        let readTail: Bool
    }
    private struct CachedTaskLog {
        let reference: TaskRowModel.LogReference
        var available: Bool?
        var completedTail: [String]?
    }
    private var taskLogPreviews: [String: CachedTaskLog] = [:]
    private var taskLogRead: (lookup: TaskLogLookup, work: Task<Void, Never>)?
    private let status = NSTextField(labelWithString: "Loading…")
    private let scroll = OverlayScrollView()
    let systemSummary = SystemSummaryView()
    private let sampleSystem: @Sendable () async -> SystemInformation
    private var inFlightSystemSample: Task<SystemInformation, Never>?
    private var systemTask: Task<Void, Never>?
    private var systemRefreshPending = false
    private var panelIsOpen = false
    let preventSleep = PointerButton(checkboxWithTitle: "Keep Mac awake with the lid closed", target: nil, action: nil)
    private let sleepControl: SleepControl
    private let setIdleSleepAssertion: (Bool) throws -> Void
    private var sleepTask: Task<Void, Never>?
    private var sleepSettingInFlight: Bool?
    private var pendingSleepChange: (disabled: Bool, onError: ((String) -> Void)?)?
    private var confirmedSleepDisabled = false
    private var idleSleepAssertionHeld = false
    private var sleepSettingAvailable = false
    private var powerSourceChangePending = false
    private let sleepVerificationInterval: TimeInterval
    private var sleepVerificationTimer: Timer?
    private var snapshot: AttributedSnapshot = .empty
    private var hasCurrentFullSnapshot = false
    private var latestBadgeCount: Int?
    private var projectByPID: [pid_t: String]?
    private(set) var rows: [ProcessRow] = []
    private var renderedTab: Int?
    private var otherExpanded = false
    private var timer: Timer?
    private var backgroundUpdates = false
    enum CaptureMode: Sendable { case badge, full }
    private let captureSnapshot: @Sendable (CaptureMode) async -> AttributedSnapshot
    private var refreshTask: Task<Void, Never>?
    private var refreshPending = false
    private var bulkStopCheck: Task<Void, Never>?
    private let stopProcessTree: @Sendable ([ProcessEntry]) async -> StopResult
    private var stopTask: Task<Void, Never>?
    private var followupTask: Task<Void, Never>?
    private var cliRunSubmissions: [String: UUID] = [:]
    private var cliRunRejections: [(taskID: String, reason: String)] = []
    private var statusMessage: String?
    private var stopErrors: String?
    private var stoppingPIDs: Set<pid_t> = []
    private var expandedSessions: [String: Bool] = [:]
    private var searchDisclosure: [String: Bool] = [:]
    private var searchOtherExpanded: Bool?
    private var expandedProcess: pid_t?
    private var fullCommand = false
    var onSnapshot: ((AttributedSnapshot) -> Void)?
    var onSleepState: ((Bool?) -> Void)?

    init(captureSnapshot: @escaping @Sendable (CaptureMode) async -> AttributedSnapshot = { mode in
            await Task.detached(priority: .utility) {
                mode == .badge ? Attribution.badgeSnapshot() : Attribution.snapshot()
            }.value
        }, sleepControl: SleepControl = SleepControl(), setIdleSleepAssertion: ((Bool) throws -> Void)? = nil,
        sleepVerificationInterval: TimeInterval = 60,
        stopProcessTree: @escaping @Sendable ([ProcessEntry]) async -> StopResult = { await ProcessService.stop($0) },
        sampleSystem: @escaping @Sendable () async -> SystemInformation = { await SystemInformation.read() },
        taskDateContext: @escaping () -> TaskRowModel.DateContext = { .init() }) {
        self.captureSnapshot = captureSnapshot
        self.sleepControl = sleepControl
        self.setIdleSleepAssertion = setIdleSleepAssertion ?? IdleSleepAssertion().setEnabled
        self.sleepVerificationInterval = sleepVerificationInterval
        self.stopProcessTree = stopProcessTree
        self.sampleSystem = sampleSystem
        self.taskDateContext = taskDateContext
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        view = UIBackgroundView(frame: NSRect(origin: .zero, size: Self.panelSize))
        preferredContentSize = Self.panelSize
        tabs.selectedSegment = 0
        tabs.target = self
        tabs.action = #selector(filtersChanged)
        tabs.segmentStyle = .rounded
        search.placeholderString = "Name, port, project, or PID"
        search.delegate = self
        search.sendsSearchStringImmediately = true
        let refresh = PointerButton(image: NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "Refresh")!, target: self, action: #selector(refreshNow))
        refresh.bezelStyle = .rounded
        refresh.controlSize = .regular
        refresh.toolTip = "Refresh now"
        let quit = PointerButton(title: "Quit", target: NSApp, action: #selector(NSApplication.terminate(_:)))
        quit.bezelStyle = .rounded
        quit.controlSize = .small
        quit.font = .systemFont(ofSize: 11)
        FooterTextStyle.apply(to: status)
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        preventSleep.cell = AlignedCheckboxCell(textCell: preventSleep.title)
        preventSleep.setButtonType(.switch)
        preventSleep.target = self
        preventSleep.action = #selector(togglePreventSleep)
        preventSleep.font = .systemFont(ofSize: 12)
        refreshSleepCheckbox()
        openAtLogin.cell = AlignedCheckboxCell(textCell: openAtLogin.title)
        openAtLogin.setButtonType(.switch)
        openAtLogin.target = self
        openAtLogin.action = #selector(toggleOpenAtLogin)
        openAtLogin.font = .systemFont(ofSize: 12)
        openAtLogin.toolTip = "Open Processes when you log in. Missed background tasks run only while the app is open."
        preventSleep.toolTip = "The first change requires an administrator password to set up access. Later changes need no password. Works on power and battery. Do not put an awake Mac in a bag."
        let column = NSTableColumn(identifier: .init("process"))
        column.width = 560
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.rowSizeStyle = .custom
        table.intercellSpacing = .zero
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(rowClicked)
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        scroll.documentView = table
        let separator = NSBox()
        separator.boxType = .separator
        for child in [tabs, search, refresh, scroll, separator, systemSummary, preventSleep, openAtLogin, status, quit] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
        }
        NSLayoutConstraint.activate([
            tabs.topAnchor.constraint(equalTo: view.topAnchor, constant: 12),
            tabs.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            tabs.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            tabs.heightAnchor.constraint(equalToConstant: 28),
            search.topAnchor.constraint(equalTo: tabs.bottomAnchor, constant: 8),
            search.leadingAnchor.constraint(equalTo: tabs.leadingAnchor),
            search.trailingAnchor.constraint(equalTo: refresh.leadingAnchor, constant: -8),
            search.heightAnchor.constraint(equalToConstant: 28),
            refresh.trailingAnchor.constraint(equalTo: tabs.trailingAnchor),
            refresh.centerYAnchor.constraint(equalTo: search.centerYAnchor),
            refresh.widthAnchor.constraint(equalToConstant: 28),
            refresh.heightAnchor.constraint(equalToConstant: 28),
            scroll.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: separator.topAnchor),
            separator.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -65),
            systemSummary.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -8),
            systemSummary.leadingAnchor.constraint(equalTo: tabs.leadingAnchor),
            systemSummary.trailingAnchor.constraint(equalTo: quit.leadingAnchor, constant: -8),
            systemSummary.heightAnchor.constraint(equalToConstant: 14),
            preventSleep.leadingAnchor.constraint(equalTo: tabs.leadingAnchor),
            preventSleep.trailingAnchor.constraint(lessThanOrEqualTo: openAtLogin.leadingAnchor, constant: -12),
            openAtLogin.trailingAnchor.constraint(equalTo: tabs.trailingAnchor),
            openAtLogin.centerYAnchor.constraint(equalTo: preventSleep.centerYAnchor),
            preventSleep.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 8),
            status.leadingAnchor.constraint(equalTo: tabs.leadingAnchor),
            status.bottomAnchor.constraint(equalTo: systemSummary.topAnchor, constant: -2),
            status.trailingAnchor.constraint(lessThanOrEqualTo: quit.leadingAnchor, constant: -8),
            quit.trailingAnchor.constraint(equalTo: tabs.trailingAnchor),
            quit.centerYAnchor.constraint(equalTo: view.bottomAnchor, constant: -22),
            quit.widthAnchor.constraint(greaterThanOrEqualToConstant: 64),
            quit.heightAnchor.constraint(equalToConstant: 24)
        ])
    }

    private func refreshSleepState() {
        guard sleepTask == nil else { return }
        let reapply = powerSourceChangePending
        powerSourceChangePending = false
        updateSleepState(setting: nil, allowAuthorization: false, reapplyAfterRead: reapply)
    }

    private func updateSleepVerificationTimer() {
        guard confirmedSleepDisabled || idleSleepAssertionHeld else {
            sleepVerificationTimer?.invalidate()
            sleepVerificationTimer = nil
            return
        }
        guard sleepVerificationTimer == nil else { return }
        let timer = Timer(timeInterval: sleepVerificationInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshSleepState() }
        }
        timer.tolerance = sleepVerificationInterval / 6
        RunLoop.main.add(timer, forMode: .common)
        sleepVerificationTimer = timer
    }

    func powerSourceDidChange() {
        // Apple Silicon can reevaluate lid sleep when external power changes.
        powerSourceChangePending = true
        refreshSleepState()
    }

    private func updateSleepState(
        setting: Bool?,
        allowAuthorization: Bool,
        reapplyAfterRead: Bool = false,
        onError: ((String) -> Void)? = nil
    ) {
        sleepSettingInFlight = setting
        sleepTask = Task { [weak self, sleepControl] in
            var message: String?
            if let setting {
                do {
                    try await sleepControl.setDisabled(setting, allowAuthorization: allowAuthorization)
                } catch {
                    message = error.localizedDescription
                }
            }
            guard let self else { return }
            do {
                var disabled = try await sleepControl.read()
                if reapplyAfterRead, disabled, pendingSleepChange == nil {
                    do {
                        try await sleepControl.setDisabled(true, allowAuthorization: false)
                    } catch {
                        message = error.localizedDescription
                        disabled = try await sleepControl.read()
                    }
                }
                confirmedSleepDisabled = disabled
                sleepSettingAvailable = true
                do {
                    try setIdleSleepAssertion(disabled)
                    idleSleepAssertionHeld = disabled
                } catch {
                    message = error.localizedDescription
                }
                onSleepState?(disabled)
            } catch {
                sleepSettingAvailable = false
                onSleepState?(nil)
                message = "Could not read the sleep setting: \(error.localizedDescription)"
            }
            updateSleepVerificationTimer()
            if let message {
                statusMessage = message
                rebuildRows()
            }
            sleepSettingInFlight = nil
            sleepTask = nil
            if let change = pendingSleepChange {
                pendingSleepChange = nil
                if !sleepSettingAvailable || change.disabled != confirmedSleepDisabled {
                    updateSleepState(setting: change.disabled, allowAuthorization: true, onError: change.onError)
                }
            }
            if powerSourceChangePending { refreshSleepState() }
            if panelIsOpen { refreshSleepCheckbox() }
            if let message { onError?(message) }
        }
    }

    @objc private func toggleOpenAtLogin() {
        onSetLoginItem?(openAtLogin.state != .on)
        refreshLoginItemState()
    }

    func refreshLoginItemState() {
        let state: NSControl.StateValue = loginItemEnabled() ? .on : .off
        if openAtLogin.state != state { openAtLogin.state = state }
    }

    @objc private func togglePreventSleep() {
        setPreventSleepDisabled(preventSleep.state != .on)
    }

    private func displaySleepSetting(_ disabled: Bool) {
        let state: NSControl.StateValue = disabled ? .on : .off
        if preventSleep.state != state { preventSleep.state = state }
    }

    private func refreshSleepCheckbox() {
        displaySleepSetting(pendingSleepChange?.disabled ?? sleepSettingInFlight ?? confirmedSleepDisabled)
        if preventSleep.isEnabled != sleepSettingAvailable { preventSleep.isEnabled = sleepSettingAvailable }
    }

    func prepareSleepMenu() async {
        refreshSleepState()
        while let sleepTask { await sleepTask.value }
        refreshSleepCheckbox()
    }

    func setPreventSleepDisabled(_ disabled: Bool, onError: ((String) -> Void)? = nil) {
        displaySleepSetting(disabled)
        if sleepTask == nil {
            updateSleepState(setting: disabled, allowAuthorization: true, onError: onError)
        } else {
            pendingSleepChange = (disabled, onError)
        }
    }

    func startBackgroundUpdating() {
        backgroundUpdates = true
        scheduleRefresh(every: 15, tolerance: 3)
        // Establish the sleep badge and idle assertion once at launch.
        refreshSleepState()
        refreshNow()
    }

    func startUpdating() {
        showCachedRows()
        view.window?.makeFirstResponder(nil)
        refreshSleepState()
        scheduleRefresh(every: 3, tolerance: 0.3)
        refreshSystemInformation()
        requestProcessRefresh()
    }

    /// Render synchronously from the latest snapshot before starting the next scan.
    func showCachedRows() {
        _ = view
        if !panelIsOpen { revalidateTaskLogPreviews() }
        panelIsOpen = true
        refreshLoginItemState()
        refreshSleepCheckbox()
        rebuildRows()
    }

    func stopUpdating() {
        panelIsOpen = false
        projectByPID = nil
        // Let an outstanding sample finish so reopening cannot start another worker on top of it.
        systemRefreshPending = false
        timer?.invalidate()
        timer = nil
        taskTicker?.invalidate()
        taskTicker = nil
        taskPreview.cancelPendingLookup()
        updateTaskLogLookup(nil)
        if backgroundUpdates { scheduleRefresh(every: 15, tolerance: 3) }
        // A pending snapshot and stop continue when the popover closes.
    }

    private func scheduleRefresh(every seconds: TimeInterval, tolerance: TimeInterval) {
        timer?.invalidate()
        let refreshTimer = Timer(timeInterval: seconds, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.refreshTaskDatesIfNeeded()
                self.refreshSystemInformation()
                self.refreshIfNeeded()
            }
        }
        refreshTimer.tolerance = tolerance
        RunLoop.main.add(refreshTimer, forMode: .common)
        timer = refreshTimer
    }

    @objc func refreshNow() {
        if panelIsOpenForTasks {
            revalidateTaskLogPreviews()
            taskPreview.refreshLookup()
            rebuildRows()
        }
        refreshSystemInformation()
        requestProcessRefresh()
    }

    private func requestProcessRefresh() {
        if refreshTask != nil || bulkStopCheck != nil { refreshPending = true }
        refreshIfNeeded()
    }

    private func refreshIfNeeded() {
        guard refreshTask == nil, bulkStopCheck == nil else { return }
        refreshPending = false
        let mode: CaptureMode = !panelIsOpen || panelIsOpenForTasks ? .badge : .full
        refreshTask = Task { [weak self, captureSnapshot] in
            let result = await captureSnapshot(mode)
            guard let self else { return }
            if mode == .badge { receiveBadge(result) }
            else { receive(result) }
            refreshTask = nil
            if refreshPending { refreshIfNeeded() }
        }
    }

    /// The popover and quick menu can await the same sample across a visibility change.
    func systemSample() -> Task<SystemInformation, Never> {
        if let inFlightSystemSample { return inFlightSystemSample }
        let sample = Task { [weak self, sampleSystem] in
            let information = await sampleSystem()
            self?.inFlightSystemSample = nil
            return information
        }
        inFlightSystemSample = sample
        return sample
    }

    private func refreshSystemInformation() {
        guard panelIsOpen else { return }
        guard systemTask == nil else {
            systemRefreshPending = true
            return
        }
        let sample = systemSample()
        systemTask = Task { [weak self] in
            let information = await sample.value
            guard let self else { return }
            systemTask = nil
            guard panelIsOpen else { return }
            systemSummary.update(information)
            if systemRefreshPending {
                systemRefreshPending = false
                refreshSystemInformation()
            }
        }
    }

    private func receiveBadge(_ result: AttributedSnapshot) {
        latestBadgeCount = result.leftoverCount
        // Equal counts can still represent different processes.
        hasCurrentFullSnapshot = false
        if panelIsOpen, !panelIsOpenForTasks { rebuildRows() }
        onSnapshot?(result)
    }

    func receive(_ result: AttributedSnapshot) {
        snapshot = result
        hasCurrentFullSnapshot = true
        projectByPID = nil
        if !expandedSessions.isEmpty || !searchDisclosure.isEmpty {
            let sessionIDs = Set((result.liveSessions + result.leftoverSessions).map(\.id))
            expandedSessions = expandedSessions.filter { sessionIDs.contains($0.key) }
            searchDisclosure = searchDisclosure.filter { sessionIDs.contains($0.key) }
        }
        onSnapshot?(result)
        if panelIsOpen, tabs.selectedSegment != Self.tasksTab { rebuildRows() }
    }

    private func indexProjects() {
        var projects: [pid_t: String] = [:]
        for session in snapshot.liveSessions + snapshot.leftoverSessions {
            for item in session.processes {
                projects[item.id] = session.projectPath
                for entry in item.tree { projects[entry.pid] = session.projectPath }
            }
            if let pid = session.agentPID { projects[pid] = session.projectPath }
        }
        projectByPID = projects
    }

    func selectTab(_ index: Int) {
        _ = view
        tabs.selectedSegment = index
        filtersChanged()
    }

    func setQuery(_ value: String) {
        if search.stringValue != value { searchDisclosure = [:]; searchOtherExpanded = nil }
        search.stringValue = value
        rebuildRows()
    }

    func controlTextDidChange(_ obj: Notification) { searchDisclosure = [:]; searchOtherExpanded = nil; rebuildRows() }
    @objc private func filtersChanged() {
        if search.currentEditor() != nil { view.window?.makeFirstResponder(nil) }
        let leavingTasks = panelIsOpen && renderedTab == Self.tasksTab && !panelIsOpenForTasks
        updateSearchPlaceholder()
        rebuildRows()
        if leavingTasks {
            updateTaskLogLookup(nil)
            requestProcessRefresh()
        }
    }

    private func updateSearchPlaceholder() {
        search.placeholderString = tabs.selectedSegment == Self.tasksTab ? "Name, command, or folder" : "Name, port, project, or PID"
    }

    private func matches(_ entry: ProcessEntry, query: String, project: String = "") -> Bool {
        return query.isEmpty || [entry.displayName, entry.name, entry.command, entry.workingDirectory, String(entry.pid), project, projectByPID?[entry.pid] ?? ""]
            .contains { $0.localizedCaseInsensitiveContains(query) }
            || entry.listeningPorts.contains { $0.localizedCaseInsensitiveContains(query) }
    }

    private func matchingProcesses(_ session: AgentSession, query: String) -> [AttributedProcess] {
        session.processes.filter { $0.depth == 0 && matches($0.entry, query: query, project: session.projectPath + " " + session.kind.displayName) }
    }

    private func rebuildRows(taskDates: TaskRowModel.DateContext? = nil) {
        guard panelIsOpen else { return }
        let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let showsProcesses = !panelIsOpenForTasks
        let loadingProcesses = showsProcesses && !hasCurrentFullSnapshot
        if !query.isEmpty, showsProcesses, !loadingProcesses, projectByPID == nil { indexProjects() }
        if tabs.selectedSegment != Self.tasksTab { taskPreview.cancelPendingLookup() }
        var nextRows: [ProcessRow] = []
        var processCount = 0
        let now = Int(Date().timeIntervalSince1970)
        func appendProcess(_ item: AttributedProcess, leftover: Bool = false) {
            nextRows.append(.process(item, leftover: leftover, stopping: stoppingPIDs.contains(item.id)))
            if expandedProcess == item.id { nextRows.append(.details(item, fullCommand)) }
        }
        func appendSession(_ session: AgentSession, items: [AttributedProcess], leftover: Bool) {
            guard query.isEmpty || !items.isEmpty ||
                (session.projectPath + " " + session.kind.displayName).localizedCaseInsensitiveContains(query) else { return }
            if let last = nextRows.last {
                switch last {
                case .leftovers, .message: break
                default: nextRows.append(.gap)
                }
            }
            let expanded = query.isEmpty ? (expandedSessions[session.id] ?? (leftover || session.uiPriority == 2)) : (searchDisclosure[session.id] ?? true)
            let age = ProcessEntry.durationLabel(seconds: max(0, now - Int(session.startedSeconds)))
            nextRows.append(.session(session, expanded, leftover, age: age))
            if expanded {
                let ordered = items.enumerated().sorted {
                    let l = $0.element.role == .mcp, r = $1.element.role == .mcp
                    return l == r ? $0.offset < $1.offset : !l
                }.map(\.element)
                for item in ordered { appendProcess(item, leftover: leftover) }
            }
        }
        if panelIsOpenForTasks {
            let dates = taskDates ?? taskDateContext()
            renderedTaskDates = dates
            appendTaskRows(query: query, dateContext: dates, rows: &nextRows)
        } else if loadingProcesses {
            nextRows.append(.message("Loading processes…"))
        } else if tabs.selectedSegment == 1 {
            let matching = snapshot.all.filter { matches($0, query: query) }
            processCount = matching.count
            for entry in matching.sorted(by: {
                let l = $0.residentBytes ?? 0, r = $1.residentBytes ?? 0
                return l == r ? $0.pid < $1.pid : l > r
            }) {
                appendProcess(AttributedProcess(entry: entry, role: entry.listeningPorts.isEmpty ? .other : .server, depth: 0, tree: [entry]))
            }
        } else {
            let leftovers = snapshot.leftoverSessions.map { ($0, matchingProcesses($0, query: query)) }
            let count = leftovers.reduce(0) { $0 + $1.1.count }
            if count > 0 {
                let canStop = snapshot.bulkStopSessions.contains { $0.processes.contains { $0.depth == 0 } }
                nextRows.append(.leftovers(count, canStop: canStop))
                for (session, items) in leftovers where !items.isEmpty { appendSession(session, items: items, leftover: true) }
            } else if query.isEmpty && snapshot.leftoverCount == 0 {
                nextRows.append(.message("No processes left behind by agents ✓"))
            }
            let ordered = snapshot.liveSessions.enumerated().sorted {
                let l = $0.element.uiPriority, r = $1.element.uiPriority
                return l == r ? $0.offset < $1.offset : l > r
            }.map(\.element)
            for session in ordered { appendSession(session, items: matchingProcesses(session, query: query), leftover: false) }
            let other = snapshot.otherServers.filter { matches($0.entry, query: query) }
            if !other.isEmpty {
                if !nextRows.isEmpty { nextRows.append(.gap) }
                let expanded = query.isEmpty ? otherExpanded : (searchOtherExpanded ?? true)
                nextRows.append(.other(other.count, expanded))
                if expanded { for item in other { appendProcess(item) } }
            }
        }
        if nextRows.isEmpty { nextRows = [.message("No results found")] }
        let defaultStatus: String
        if panelIsOpenForTasks {
            defaultStatus = taskStatusLine
        } else if loadingProcesses {
            defaultStatus = latestBadgeCount.map { "Left behind: \($0)" } ?? ""
        } else if tabs.selectedSegment == 1 {
            defaultStatus = "Processes: \(processCount) · RSS · every 3 s"
        } else {
            defaultStatus = "Sessions: \(snapshot.liveSessions.count) · left behind: \(snapshot.leftoverCount) · every 3 s"
        }
        let cliStatus = panelIsOpenForTasks ? cliRunStatus : nil
        let text = cliStatus ?? statusMessage ?? defaultStatus
        if status.stringValue != text { status.stringValue = text }
        let tooltip = cliStatus ?? stopErrors ?? text
        if status.toolTip != tooltip { status.toolTip = tooltip }
        applyRows(nextRows)
        updateTaskTicker()
    }

    /// Find a cheap alignment before asking the diff to find the best one.
    /// Each mismatch either consumes the edit budget or ends the check.
    static func rowChanges(from previous: [ProcessRow.Identity], to next: [ProcessRow.Identity])
        -> CollectionDifference<ProcessRow.Identity>? {
        if previous == next { return CollectionDifference([]) }
        var budget = 24
        guard abs(previous.count - next.count) <= budget else { return nil }
        var oldIndex = 0
        var newIndex = 0
        while oldIndex < previous.count, newIndex < next.count {
            if previous[oldIndex] == next[newIndex] {
                oldIndex += 1
                newIndex += 1
                continue
            }
            guard budget > 0 else { return nil }
            let oldLookahead = previous[(oldIndex + 1)..<min(previous.count, oldIndex + budget + 1)]
            let newLookahead = next[(newIndex + 1)..<min(next.count, newIndex + budget + 1)]
            let removal = oldLookahead.firstIndex(of: next[newIndex]).map { $0 - oldIndex }
            let insertion = newLookahead.firstIndex(of: previous[oldIndex]).map { $0 - newIndex }
            if let insertion, insertion <= (removal ?? budget) {
                newIndex += insertion
                budget -= insertion
            } else if let removal {
                oldIndex += removal
                budget -= removal
            } else {
                oldIndex += 1
                newIndex += 1
                budget -= 2
            }
        }
        guard previous.count - oldIndex + next.count - newIndex <= budget else { return nil }
        return next.difference(from: previous)
    }

    private func applyRows(_ nextRows: [ProcessRow]) {
        // Kept rows keep their cells: give them the shared status width too (a no-op when it did not change).
        defer {
            let visible = table.rows(in: table.visibleRect)
            if visible.location != NSNotFound {
                for row in visible.location..<NSMaxRange(visible) {
                    (table.view(atColumn: 0, row: row, makeIfNecessary: false) as? TaskCell)?.statusWidth = taskStatusWidth
                }
            }
        }
        let tab = tabs.selectedSegment
        let changes = renderedTab == tab ? Self.rowChanges(from: rows.map(\.identity), to: nextRows.map(\.identity)) : nil
        renderedTab = tab
        guard let changes else {
            rows = nextRows
            table.reloadData()
            return
        }
        var removed = IndexSet()
        var inserted = IndexSet()
        for change in changes {
            switch change {
            case .remove(let index, _, _): removed.insert(index)
            case .insert(let index, _, _): inserted.insert(index)
            }
        }
        var changed = IndexSet()
        var changedHeights = IndexSet()
        let previousIndices = rows.indices.lazy.filter { !removed.contains($0) }
        let nextIndices = nextRows.indices.lazy.filter { !inserted.contains($0) }
        for (oldIndex, newIndex) in zip(previousIndices, nextIndices) {
            let old = rows[oldIndex], new = nextRows[newIndex]
            guard !old.hasSameContent(as: new) else { continue }
            changed.insert(newIndex)
            if old.height != new.height { changedHeights.insert(newIndex) }
        }
        guard !changes.isEmpty || !changed.isEmpty else { return }

        rows = nextRows
        if !changes.isEmpty {
            table.beginUpdates()
            if !removed.isEmpty { table.removeRows(at: removed, withAnimation: []) }
            if !inserted.isEmpty { table.insertRows(at: inserted, withAnimation: []) }
            table.endUpdates()
        }
        if !changedHeights.isEmpty { table.noteHeightOfRows(withIndexesChanged: changedHeights) }
        if !changed.isEmpty { table.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(integer: 0)) }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { rows[row].height }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch rows[row] {
        case .process(let item, let leftover, let stopping):
            let cell = tableView.makeView(withIdentifier: .init("process"), owner: self) as? ProcessCell ?? ProcessCell()
            cell.identifier = .init("process")
            cell.configure(item, leftover: leftover, stopping: stopping)
            cell.onStop = { [weak self] in self?.stopItems([item]) }
            cell.onDetails = { [weak self] in self?.toggleProcess(item.id) }
            return cell
        case .details(let item, let full):
            let cell = InlineDetailsCell(item: item, fullCommand: full)
            cell.onStop = { [weak self] in self?.stopItems([item]) }
            cell.onShowAll = { [weak self] in self?.fullCommand.toggle(); self?.rebuildRows() }
            return cell
        case .leftovers(let count, let canStop):
            return UISectionCell(title: "⚠ Left behind by agents (\(count))", buttonTitle: canStop ? "Stop all" : nil) { [weak self] in self?.confirmStopAll() }
        case .session(let session, let expanded, let leftover, let age):
            return SessionHeaderCell(session: session, expanded: expanded, leftover: leftover, age: age)
        case .message(let text):
            return UISectionCell(title: text, success: text.contains("✓"))
        case .other(let count, let expanded):
            return SessionHeaderCell(otherCount: count, expanded: expanded)
        case .gap: return NSView()
        case .notice(let text, let button, let action):
            return UISectionCell(title: text, buttonTitle: button, handler: action)
        case .taskSection(let count):
            return UISectionCell(title: "Background tasks (\(count))", buttonTitle: "Add task…", neutral: true) { [weak self] in self?.editTask(nil) }
        case .task(let model, let expanded):
            let cell = TaskCell()
            cell.statusWidth = taskStatusWidth
            cell.configure(model, expanded: expanded)
            cell.onToggle = { [weak self, weak cell] enabled in
                guard let cell else { return }
                self?.setTask(model.task, enabled: enabled, cell: cell)
            }
            return cell
        case .taskDetails(let model, let full):
            let cell = TaskDetailsCell(model: model, fullHistory: full)
            let runID = scheduler?.runtime(model.task.id)?.current?.runID
            if let preview = model.runPreview {
                cell.onRun = { [weak self] in
                    self?.performTaskAction { [weak self] scheduler in
                        try await scheduler.runNow(preview)
                        self?.statusMessage = nil
                    }
                }
            }
            cell.onStop = { [weak self] in self?.performTaskAction { try await $0.stop(model.task, runID: runID) } }
            cell.onEdit = { [weak self] in self?.editTask(model.task) }
            cell.onDelete = { [weak self] in self?.confirmDelete(model.task) }
            cell.onToggleHistory = { [weak self] in self?.fullTaskHistory.toggle(); self?.rebuildRows() }
            return cell
        }
    }

    @objc private func rowClicked() { activateRow(table.clickedRow) }

    func activateRow(_ index: Int) {
        guard rows.indices.contains(index) else { return }
        switch rows[index] {
        case .other(_, let expanded):
            if search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { otherExpanded = !expanded }
            else { searchOtherExpanded = !expanded }
            rebuildRows()
        case .session(let session, let expanded, _, _):
            guard session.processes.contains(where: { $0.depth == 0 }) else { return }
            if search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { expandedSessions[session.id] = !expanded }
            else { searchDisclosure[session.id] = !expanded }
            rebuildRows()
        case .process(let item, _, _): toggleProcess(item.id)
        case .task(let model, _): toggleTask(model.task.id)
        default: break
        }
    }

    func toggleProcess(_ pid: pid_t) {
        expandedProcess = expandedProcess == pid ? nil : pid
        fullCommand = false
        rebuildRows()
    }

    private func confirmStopAll() {
        guard hasCurrentFullSnapshot, stopTask == nil, bulkStopCheck == nil else { return }
        let sessions = snapshot.bulkStopSessions
        let items = sessions.flatMap { $0.processes.filter { $0.depth == 0 } }
        guard !items.isEmpty else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Stop the listed processes left behind by agents?"
        alert.informativeText = "The following processes and their children will be stopped:\n\n" + sessions.flatMap { session in
            session.processes.filter { $0.depth == 0 }.map { "• \($0.entry.displayName)\($0.entry.listeningPorts.map { " :" + $0 }.joined()) · \(session.kind.displayName) · \(session.uiProjectName) · PID \($0.id)" }
        }.joined(separator: "\n") + "\n\nUnresponsive processes will be force quit."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Stop all")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        stopConfirmedLeftovers(items)
    }

    func stopConfirmedLeftovers(_ items: [AttributedProcess]) {
        guard stopTask == nil, bulkStopCheck == nil, !items.isEmpty else { return }
        let confirmed = Set(items.flatMap(\.tree).map(ProcessBirth.init))
        let inFlight = refreshTask
        bulkStopCheck = Task { [weak self, captureSnapshot] in
            await inFlight?.value
            // Start a full capture after confirmation, even if the popover has closed.
            let fresh = await captureSnapshot(.full)
            guard let self else { return }
            receive(fresh)
            bulkStopCheck = nil
            let eligible = fresh.bulkStopSessions.flatMap(\.processes).compactMap { item -> AttributedProcess? in
                guard item.depth == 0 else { return nil }
                let tree = item.tree.filter { confirmed.contains(ProcessBirth($0)) }
                guard let first = tree.first else { return nil }
                let representative = confirmed.contains(ProcessBirth(item.entry)) ? item.entry : first
                return AttributedProcess(entry: representative, role: item.role, depth: 0, tree: tree)
            }
            if eligible.isEmpty {
                statusMessage = "No confirmed processes are still eligible for Stop All"
                stopErrors = nil
                rebuildRows()
            } else {
                stopItems(eligible)
            }
            if refreshPending { refreshIfNeeded() }
        }
        statusMessage = "Checking confirmed leftovers…"
        stopErrors = nil
        rebuildRows()
    }

    func stopItems(_ items: [AttributedProcess]) {
        guard hasCurrentFullSnapshot, stopTask == nil, bulkStopCheck == nil else { return }
        var seen: Set<pid_t> = []
        let tree = items.flatMap(\.tree).filter { seen.insert($0.pid).inserted }
        guard !tree.isEmpty else { return }
        stoppingPIDs = Set(items.map(\.id))
        stopErrors = nil
        statusMessage = "Stopping \(items.count)…"
        rebuildRows()
        stopTask = Task { [weak self, stopProcessTree] in
            let result = await stopProcessTree(tree)
            guard let self else { return }
            stoppingPIDs = []
            let total = result.stopped.count + result.killed.count
            statusMessage = "Stopped: \(uiProcessCount(total)), \(result.killed.count) force quit"
                + (result.failed.isEmpty ? "" : " · errors: \(result.failed.count)")
            stopErrors = result.failed.isEmpty ? nil : result.failed.sorted { $0.key < $1.key }.map { "PID \($0.key): \($0.value)" }.joined(separator: "\n")
            stopTask = nil
            rebuildRows()
            refreshNow()
            // Collect follow-up snapshots after asynchronous process exit and regrouping.
            followupTask?.cancel()
            followupTask = Task { [weak self] in
                for delay in [300_000_000, 800_000_000] {
                    do { try await Task.sleep(nanoseconds: UInt64(delay)) } catch { return }
                    self?.refreshNow()
                }
            }
        }
    }
}

extension SessionState {
    var uiSuffix: String {
        switch self {
        case .active: ""
        case .ended: " · session ended"
        case .unverified: " · activity unverified"
        case .host: ""
        case .idle(let seconds): " · idle for \(ProcessEntry.durationLabel(seconds: seconds))"
        }
    }
}

/// An opaque AppKit surface also makes cacheDisplay screenshots match the popover.
@MainActor
final class UIBackgroundView: NSView {
    override var isOpaque: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        dirtyRect.fill()
        super.draw(dirtyRect)
    }
}

extension AgentSession {
    /// Preserve the containing project when a session is rooted in a common subdirectory.
    var uiProjectName: String {
        // The daemon's working directory is incidental; its tasks serve every thread of the app.
        if state == .host { return "app" }
        let path = projectPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty, path != "/" else { return "—" }
        if ["frontend", "backend", "client", "server", "web"].contains(projectName) {
            let parent = (projectPath as NSString).deletingLastPathComponent
            let prefix = (parent as NSString).lastPathComponent
            if !prefix.isEmpty { return prefix + "/" + projectName }
        }
        return projectName == "/" || projectName.isEmpty ? "—" : projectName
    }

    var uiMCPProcesses: [AttributedProcess] { processes.filter { $0.depth == 0 && $0.role == .mcp } }

    var uiPriority: Int {
        let items = processes.filter { $0.depth == 0 }
        if items.contains(where: { $0.role == .server || $0.role == .browser }) { return 2 }
        return items.contains(where: { $0.role != .mcp }) ? 1 : 0
    }
}

func uiProcessCount(_ count: Int) -> String {
    "\(count) " + (count == 1 ? "process" : "processes")
}

/// Overlay scrollers draw over the content, so rows (switches, "Add task…") keep the same
/// trailing inset whether or not the list scrolls, even with "Show scroll bars: Always".
final class OverlayScrollView: NSScrollView {
    override var scrollerStyle: NSScroller.Style {
        get { .overlay }
        set { super.scrollerStyle = .overlay }
    }
}

// MARK: Background tasks tab

extension ProcessListController {
    private func refreshTaskDatesIfNeeded() {
        guard panelIsOpenForTasks else { return }
        let dates = taskDateContext()
        if dates != renderedTaskDates { rebuildRows(taskDates: dates) }
    }

    private func appendTaskRows(query: String, dateContext: TaskRowModel.DateContext, rows: inout [ProcessRow]) {
        guard let scheduler else {
            taskPreview.cancelPendingLookup()
            updateTaskLogLookup(nil)
            rows.append(.message("Background tasks are not available"))
            return
        }
        if let error = scheduler.configError {
            let copy = error.backup.map { " A copy is at \(($0 as NSString).abbreviatingWithTildeInPath)." } ?? ""
            rows.append(.notice("⚠ \(error.message) Nothing will run.\(copy)", error.backup == nil ? nil : "Start over…") { [weak self] in
                if let backup = error.backup { self?.confirmResetTasks(backup: backup) }
            })
        }
        if let warning = scheduler.warning { rows.append(.notice("⚠ " + warning, nil) {}) }
        if !loginItemEnabled() {
            rows.append(.notice("Not opening at login: missed tasks run only while the app is open", "Turn on") { [weak self] in
                self?.onSetLoginItem?(true)
                self?.rebuildRows()
            })
        }
        if !taskLogPreviews.isEmpty {
            let taskIDs = Set(scheduler.tasks.map(\.id))
            taskLogPreviews = taskLogPreviews.filter { taskIDs.contains($0.key) }
        }
        let tasks = scheduler.tasks.filter { task in
            query.isEmpty || [task.name, task.executable, task.script, task.workingDirectory, task.arguments.joined(separator: " ")]
                .contains { $0.localizedCaseInsensitiveContains(query) }
        }
        rows.append(.taskSection(scheduler.tasks.count))
        if scheduler.tasks.isEmpty && scheduler.configError == nil {
            rows.append(.message("No tasks yet. Add one to run a command on a schedule."))
        } else if tasks.isEmpty && !query.isEmpty {
            rows.append(.message("No results found"))
        }
        let expandedDefinition = tasks.first { $0.id == expandedTask }
        let command = taskPreview.command(for: expandedDefinition) { [weak self] in self?.tasksDidChange() }
        var lookup: TaskLogLookup?
        for task in tasks {
            let expanded = expandedTask == task.id
            let model = TaskRowModel(task, scheduler: scheduler, expanded: expanded, dateContext: dateContext, command: command) { reference in
                let cached = taskLogPreviews[task.id].flatMap { $0.reference == reference ? $0 : nil }
                if cached?.available == nil {
                    lookup = TaskLogLookup(taskID: task.id, reference: reference,
                                           readTail: reference.includeTail && cached?.completedTail == nil)
                }
                return cached.map { TaskStore.LogPreview(available: $0.available == true, lines: $0.completedTail ?? []) }
            }
            rows.append(.task(model, expanded))
            if expanded { rows.append(.taskDetails(model, fullTaskHistory)) }
        }
        taskStatusWidth = TaskCell.statusColumnWidth(rows.compactMap { if case .task(let model, _) = $0 { model } else { nil } })
        updateTaskLogLookup(lookup)
    }

    private func revalidateTaskLogPreviews() {
        for id in taskLogPreviews.keys { taskLogPreviews[id]?.available = nil }
        updateTaskLogLookup(nil)
    }

    #if PROCESS_UI_CHECKS
    func waitForTaskLogPreview() async { await taskLogRead?.work.value }
    #endif

    private func updateTaskLogLookup(_ lookup: TaskLogLookup?) {
        guard lookup != taskLogRead?.lookup else { return }
        taskLogRead?.work.cancel()
        taskLogRead = nil
        guard let lookup, panelIsOpenForTasks, let scheduler else { return }
        let work = Task { [weak self] in
            let preview = await scheduler.previewLog(at: lookup.reference.path,
                                                     lines: lookup.readTail ? TaskDetailsCell.tailLines : nil)
            guard let self, !Task.isCancelled, taskLogRead?.lookup == lookup else { return }
            taskLogRead = nil
            if let preview {
                var cached = taskLogPreviews[lookup.taskID].flatMap { $0.reference == lookup.reference ? $0 : nil }
                    ?? CachedTaskLog(reference: lookup.reference)
                cached.available = preview.available
                if preview.available, lookup.readTail { cached.completedTail = preview.lines }
                taskLogPreviews[lookup.taskID] = cached
                tasksDidChange()
            }
        }
        taskLogRead = (lookup, work)
    }

    var panelIsOpenForTasks: Bool { panelIsOpen && tabs.selectedSegment == Self.tasksTab }

    var taskStatusLine: String {
        guard let scheduler else { return "Tasks" }
        let running = scheduler.tasks.filter { scheduler.isActive($0.id) }.count
        let failed = scheduler.failedTaskNames.count
        let enabled = scheduler.tasks.filter(\.enabled).count
        return "Tasks: \(scheduler.tasks.count) · enabled \(enabled) · running \(running)" + (failed > 0 ? " · failed \(failed)" : "")
    }

    private var cliRunStatus: String? {
        guard let rejection = cliRunRejections.last else { return nil }
        let name = scheduler?.tasks.first { $0.id == rejection.taskID }?.name ?? rejection.taskID
        return "CLI run rejected for “\(name)”. \(rejection.reason)"
    }

    func beginCLIRunRequest(for taskID: String) -> UUID {
        let token = UUID()
        cliRunSubmissions[taskID] = token
        return token
    }

    func finishCLIRunRequest(for taskID: String, token: UUID, rejection: String?) {
        guard cliRunSubmissions[taskID] == token else { return }
        cliRunSubmissions.removeValue(forKey: taskID)
        let previous = cliRunRejections.firstIndex { $0.taskID == taskID }
        if let previous { cliRunRejections.remove(at: previous) }
        if let rejection { cliRunRejections.append((taskID, rejection)) }
        if panelIsOpenForTasks, previous != nil || rejection != nil { rebuildRows() }
    }

    /// The scheduler changed (run started/finished, task edited).
    func tasksDidChange() {
        guard panelIsOpenForTasks else { return }
        rebuildRows()
    }

    /// Shows the Tasks tab with this task expanded and scrolled into view (nil: the tab only).
    func showTask(_ id: String?) {
        _ = view
        if let id, scheduler?.tasks.contains(where: { $0.id == id }) == true {
            expandedTask = id
            fullTaskHistory = false
            if !search.stringValue.isEmpty { search.stringValue = ""; searchDisclosure = [:]; searchOtherExpanded = nil }
        }
        selectTab(Self.tasksTab)
        if let id, let row = rows.firstIndex(where: { if case .task(let model, _) = $0 { model.task.id == id } else { false } }) {
            table.scrollRowToVisible(row)
        }
    }

    func toggleTask(_ id: String) {
        expandedTask = expandedTask == id ? nil : id
        fullTaskHistory = false
        rebuildRows()
    }

    /// Elapsed time and live output tick once a second while the tab shows a running task.
    func updateTaskTicker() {
        let needed = panelIsOpenForTasks && rows.contains {
            guard case .task(let model, _) = $0, case .running = model.status else { return false }
            return true
        }
        if needed, taskTicker == nil {
            let ticker = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.tickTasks() }
            }
            ticker.tolerance = 0.1
            RunLoop.main.add(ticker, forMode: .common)
            taskTicker = ticker
        } else if !needed {
            taskTicker?.invalidate()
            taskTicker = nil
        }
    }

    func tickTasks(now: Date = Date()) {
        guard panelIsOpenForTasks, let scheduler else { return }
        let visible = table.rows(in: table.visibleRect)
        guard visible.location != NSNotFound else { return }
        var changedHeights = IndexSet()
        for row in visible.location..<NSMaxRange(visible) where rows.indices.contains(row) {
            switch rows[row] {
            case .task(let model, _):
                let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? TaskCell
                cell?.updateElapsedTime(model, now: now)
            case .taskDetails(var model, let full):
                guard model.hasLiveOutput,
                      let tail = scheduler.tail(model.task.id, lines: TaskDetailsCell.tailLines),
                      tail != model.tail else { continue }
                if tail.count != model.tail.count { changedHeights.insert(row) }
                model.tail = tail
                rows[row] = .taskDetails(model, full)
                let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? TaskDetailsCell
                cell?.updateTail(tail)
            default: break
            }
        }
        if !changedHeights.isEmpty { table.noteHeightOfRows(withIndexesChanged: changedHeights) }
    }

    private func performTaskAction(_ action: @escaping @MainActor (TaskScheduler) async throws -> Void) {
        guard let scheduler else { return }
        Task { [weak self] in
            do { try await action(scheduler) }
            catch { self?.statusMessage = error.localizedDescription }
            self?.rebuildRows()
        }
    }

    private func setTask(_ task: TaskDefinition, enabled: Bool, cell: TaskCell) {
        guard let scheduler else { return }
        // The switch flips before its action. Keep it on the committed value until the write succeeds.
        cell.toggle.state = (scheduler.tasks.first { $0.id == task.id }?.enabled ?? task.enabled) ? .on : .off
        guard cell.toggle.isEnabled else { return }
        cell.toggle.isEnabled = false
        Task { [weak self, weak cell] in
            do { try await scheduler.setEnabled(task, enabled) }
            catch { self?.statusMessage = error.localizedDescription }
            if let enabled = scheduler.tasks.first(where: { $0.id == task.id })?.enabled {
                cell?.toggle.state = enabled ? .on : .off
            }
            cell?.toggle.isEnabled = true
            self?.rebuildRows()
        }
    }

    func editTask(_ task: TaskDefinition?) {
        guard let scheduler else { return }
        if scheduler.configError != nil {
            statusMessage = "tasks.json is damaged; start over before editing."
            rebuildRows()
            return
        }
        let editor = TaskEditorController(task: task)
        editor.onSave = { [weak self] value, original in
            if let original { try await scheduler.update(value, original: original) } else { try await scheduler.add(value) }
            self?.statusMessage = nil
            self?.expandedTask = value.id
            self?.rebuildRows()
        }
        editor.onRunAfterSave = { [weak self] value, argv in self?.runSavedTask(value, argv: argv) }
        editorWindow.show(editor, beforeShowing: onOpenWindow)
    }

    /// "Save and Run": runs the argv the editor showed, through the same generation- and
    /// input-checked path as Run now. A concurrent change to the saved task refuses the run.
    func runSavedTask(_ value: TaskDefinition, argv: [String]) {
        guard let scheduler else { return }
        guard let saved = scheduler.tasks.first(where: { $0.id == value.id }),
              TaskRunPreview(task: value, argv: argv).matchesExecutionInputs(of: saved) else {
            statusMessage = TaskScheduler.EditError.runPreviewChanged.localizedDescription
            rebuildRows()
            return
        }
        performTaskAction { [weak self] scheduler in
            try await scheduler.runNow(TaskRunPreview(task: saved, argv: argv))
            self?.statusMessage = nil
        }
    }

    private func confirmDelete(_ task: TaskDefinition) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete “\(task.name)”?"
        alert.informativeText = "Its schedule, run history and logs will be removed." + (scheduler?.isActive(task.id) == true ? " The current run will be stopped." : "")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Delete")
        alert.buttons[1].hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        performTaskAction { [weak self] scheduler in
            try await scheduler.delete(task)
            if self?.expandedTask == task.id { self?.expandedTask = nil }
        }
    }

    private func confirmResetTasks(backup: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Start over with an empty task list?"
        alert.informativeText = "The app will replace tasks.json only if it still matches the backup shown in the Tasks tab."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Start over")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        performTaskAction { try await $0.resetBrokenConfig(backup: backup) }
    }
}

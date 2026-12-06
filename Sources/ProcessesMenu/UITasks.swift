import AppKit

/// Editor and row previews share a bounded pool. Each preview keeps only its latest queued lookup.
@MainActor
final class TaskPreviewLookupPool {
    private nonisolated static let queue = DispatchQueue(label: "local.processes.executable-preview", qos: .utility, attributes: .concurrent)
    static let shared = TaskPreviewLookupPool { lookup in
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: lookup.resolve()) }
        }
    }

    private struct Work {
        let owner: UUID
        let lookup: TaskPreviewResolver.Lookup
        let isCurrent: () -> Bool
        let complete: (TaskPreviewResolver.Executable) -> Void
    }

    private let resolve: @Sendable (TaskPreviewResolver.Lookup) async -> TaskPreviewResolver.Executable
    private var active = 0
    private var waiting: [Work] = []

    init(resolve: @escaping @Sendable (TaskPreviewResolver.Lookup) async -> TaskPreviewResolver.Executable) {
        self.resolve = resolve
    }

    func enqueue(owner: UUID, lookup: TaskPreviewResolver.Lookup, isCurrent: @escaping () -> Bool,
                 complete: @escaping (TaskPreviewResolver.Executable) -> Void) {
        waiting.removeAll { $0.owner == owner || !$0.isCurrent() }
        waiting.append(Work(owner: owner, lookup: lookup, isCurrent: isCurrent, complete: complete))
        pump()
    }

    func cancel(owner: UUID) { waiting.removeAll { $0.owner == owner } }

    private func pump() {
        while active < 2, !waiting.isEmpty {
            let work = waiting.removeFirst()
            guard work.isCurrent() else { continue }
            active += 1
            Task { [self] in
                let result = await resolve(work.lookup)
                active -= 1
                if work.isCurrent() { work.complete(result) }
                pump()
            }
        }
    }
}

@MainActor
final class TaskPreviewResolver {
    struct Lookup: Equatable, Sendable {
        let executable: String
        let path: String

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.executable.hasSameUTF8(as: rhs.executable) && lhs.path.hasSameUTF8(as: rhs.path)
        }

        func resolve() -> Executable {
            let expanded = (executable as NSString).expandingTildeInPath
            let resolved = TaskDefinition.resolveExecutable(expanded, path: path)
            return Executable(path: resolved ?? expanded, isExecutable: resolved?.hasPrefix("/") == true)
        }
    }

    struct Executable: Sendable {
        let path: String
        let isExecutable: Bool
    }

    struct Command: Equatable {
        let argv: [String]
        let executableMissing: Bool

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.executableMissing == rhs.executableMissing && lhs.argv.hasSameUTF8(as: rhs.argv)
        }
    }

    private let pool: TaskPreviewLookupPool
    private let owner = UUID()
    private var requested: (lookup: Lookup, ticket: UUID, onResolved: () -> Void)?
    private var cached: (lookup: Lookup, executable: Executable)?

    init(pool: TaskPreviewLookupPool? = nil) { self.pool = pool ?? .shared }

    func cancelPendingLookup() {
        guard requested != nil else { return }
        requested = nil
        pool.cancel(owner: owner)
    }

    func refreshLookup() {
        cached = nil
        cancelPendingLookup()
    }

    func command(for task: TaskDefinition?, onResolved: @escaping () -> Void) -> Command? {
        guard let task else {
            cancelPendingLookup()
            return nil
        }
        if task.mode == .shell {
            cancelPendingLookup()
            return Command(argv: task.argv(), executableMissing: false)
        }
        if task.executable.isEmpty {
            cancelPendingLookup()
            return Command(argv: [""] + task.arguments, executableMissing: true)
        }

        let absolute = task.executable.hasPrefix("/")
        let lookup = Lookup(executable: task.executable, path: absolute ? "" : task.executionPath)
        if let cached, cached.lookup == lookup {
            cancelPendingLookup()
            return Command(argv: [absolute ? task.executable : cached.executable.path] + task.arguments,
                           executableMissing: !cached.executable.isExecutable)
        }
        if requested?.lookup == lookup {
            requested?.onResolved = onResolved
        } else {
            let ticket = UUID()
            requested = (lookup, ticket, onResolved)
            pool.enqueue(owner: owner, lookup: lookup, isCurrent: { [weak self] in self?.requested?.ticket == ticket }) { [weak self] result in
                guard let self, let request = requested else { return }
                requested = nil
                cached = (lookup, result)
                request.onResolved()
            }
        }
        // A probe can only change the availability warning for an absolute path, never its argv.
        return absolute ? Command(argv: [task.executable] + task.arguments, executableMissing: false) : nil
    }
}

/// What one task row shows, captured from the scheduler at rebuild time.
struct TaskRowModel: Equatable {
    /// Relative dates and localized clock times can change while run dates stay the same.
    struct DateContext: Equatable {
        let day: Date
        let calendar: Calendar
        let locale: Locale

        init(now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current) {
            day = calendar.startOfDay(for: now)
            self.calendar = calendar
            self.locale = locale
        }
    }

    struct LogReference: Equatable {
        let runID: String
        let path: String
        let includeTail: Bool

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.runID == rhs.runID && lhs.path.hasSameUTF8(as: rhs.path) && lhs.includeTail == rhs.includeTail
        }
    }

    let task: TaskDefinition
    let status: TaskDisplayStatus
    let nextRun: Date?
    /// A retry after a failed attempt; shown instead of the next run when it comes first.
    let pendingRetry: PendingRetry?
    let lastAttempt: RunRecord?
    let history: [RunRecord]
    var tail: [String]
    let commandText: String
    let runPreview: TaskRunPreview?
    let canStop: Bool
    let hasLiveOutput: Bool
    /// Log for the output shown in the expanded details.
    let logPath: String?
    let logAvailable: Bool
    /// False until the log preview has been read, so a disabled log action can say why.
    let logChecked: Bool
    let dateContext: DateContext

    @MainActor
    init(_ task: TaskDefinition, scheduler: TaskScheduler, expanded: Bool, dateContext: DateContext, command: TaskPreviewResolver.Command? = nil, logPreview: (LogReference) -> TaskStore.LogPreview? = { _ in nil }) {
        self.task = task
        self.dateContext = dateContext
        status = scheduler.status(task.id)
        nextRun = scheduler.nextRun(task.id)
        pendingRetry = scheduler.pendingRetry(task.id)
        let runtime = scheduler.runtime(task.id)
        history = runtime?.history ?? []
        lastAttempt = runtime?.lastAttempt
        canStop = scheduler.isActive(task.id)
        let liveTail = expanded ? scheduler.tail(task.id, lines: TaskDetailsCell.tailLines) : nil
        let completedRun = expanded && liveTail == nil ? history.last { $0.logPath != nil } : nil
        hasLiveOutput = liveTail != nil
        let path = hasLiveOutput ? runtime?.current?.logPath : completedRun?.logPath
        let runID = hasLiveOutput ? runtime?.current?.runID : completedRun?.id
        let log: TaskStore.LogPreview?
        if let path, let runID {
            log = logPreview(LogReference(runID: runID, path: path, includeTail: !hasLiveOutput))
        } else {
            log = nil
        }
        logPath = path
        logAvailable = log?.available ?? false
        logChecked = log != nil
        let preview = expanded ? command.map { TaskRunPreview(task: task, argv: $0.argv) } : nil
        runPreview = preview
        commandText = expanded ? preview.map { $0.argv.map(LiveTaskProcess.quoted).joined(separator: " ") }
            ?? "Resolving executable…" : ""
        tail = liveTail ?? log?.lines ?? []
    }

    /// A skip recorded after the last attempt, which the row status (the last attempt) does not show.
    var laterSkip: RunRecord? {
        guard let last = history.last, last.status == .skipped, let lastAttempt, last.id != lastAttempt.id else { return nil }
        return last
    }

    /// The pending retry when it comes before the next regular run ("retry at 14:05").
    var soonerRetry: PendingRetry? {
        guard let pendingRetry else { return nil }
        return nextRun.map { pendingRetry.at < $0 } != false ? pendingRetry : nil
    }
}

@MainActor
enum TaskFormat {
    /// DateFormatter is costly to build; rows ask for the same few shapes on every rebuild.
    private static var formatters: [String: DateFormatter] = [:]

    private static func formatter(_ context: TaskRowModel.DateContext, template: String?) -> DateFormatter {
        let calendar = context.calendar
        let key = [context.locale.identifier, "\(calendar.identifier)", "\(calendar.firstWeekday)",
                   calendar.timeZone.identifier, template ?? "short"].joined(separator: "|")
        if let cached = formatters[key] { return cached }
        let formatter = DateFormatter()
        formatter.locale = context.locale
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        if let template { formatter.setLocalizedDateFormatFromTemplate(template) } else { formatter.timeStyle = .short }
        formatters[key] = formatter
        return formatter
    }

    static func when(_ date: Date, in context: TaskRowModel.DateContext) -> String {
        let calendar = context.calendar
        let day = calendar.startOfDay(for: date)
        let days = calendar.dateComponents([.day], from: context.day, to: day).day
        let time = formatter(context, template: nil).string(from: date)
        switch days {
        case 0: return time
        case 1: return "tomorrow " + time
        case -1: return "yesterday " + time
        default:
            return formatter(context, template: abs(days ?? 6) < 6 ? "EEE" : "MMMd").string(from: date) + " " + time
        }
    }

    /// Units keep durations from reading as clock times next to start times.
    nonisolated static func duration(_ seconds: TimeInterval) -> String {
        guard let value = RunRecord.displaySeconds(seconds) else { return "—" }
        if value < 60 { return "\(value) s" }
        if value < 3600 { return String(format: "%d min %02d s", value / 60, value % 60) }
        return String(format: "%d h %02d min", value / 3600, value % 3600 / 60)
    }

    /// Interval schedules say "Every 24 h" so they are not confused with "Daily at HH:MM".
    nonisolated static func schedule(_ schedule: TaskSchedule) -> String {
        if case .interval(let minutes, let aligned) = schedule, schedule.isValid, minutes % 1440 == 0 {
            return (minutes == 1440 ? "Every 24 h" : "Every \(minutes / 1440) days") + (aligned ? TaskSchedule.onTheClockSuffix : "")
        }
        return schedule.summary
    }

    static func color(_ status: TaskDisplayStatus) -> NSColor {
        switch status {
        case .disabled: .tertiaryLabelColor
        case .waiting: .secondaryLabelColor
        case .running, .waitingForNetwork: .systemBlue
        case .finished(let record): color(record.status)
        }
    }

    static func color(_ status: RunStatus) -> NSColor {
        switch status {
        case .succeeded: .systemGreen
        case .failed, .timedOut, .interrupted, .launchFailed: .systemRed
        case .stopped: .secondaryLabelColor
        case .skipped: .systemYellow
        }
    }

    /// A shape per state, so status never depends on color alone.
    static func symbolName(_ status: TaskDisplayStatus) -> String {
        switch status {
        case .disabled: "pause.circle"
        case .waiting: "clock"
        case .waitingForNetwork: "wifi"
        case .running: "arrow.triangle.2.circlepath"
        case .finished(let record): symbolName(record.status)
        }
    }

    static func symbolName(_ status: RunStatus) -> String {
        switch status {
        case .succeeded: "checkmark.circle.fill"
        case .failed, .launchFailed: "xmark.circle.fill"
        case .timedOut: "clock.badge.xmark"
        case .interrupted: "exclamationmark.circle.fill"
        case .stopped: "stop.circle"
        case .skipped: "forward.end.circle"
        }
    }

    static func accessibilityName(_ status: TaskDisplayStatus) -> String {
        switch status {
        case .disabled: "Disabled"
        case .waiting: "Waiting"
        case .waitingForNetwork: "Waiting for network"
        case .running: "Running"
        case .finished(let record): record.resultLabel
        }
    }

    /// Shows a tinted ~10 pt status symbol in `view`. Monochrome keeps knocked-out marks (✓, ✗) readable.
    static func show(_ name: String, color: NSColor, label: String, in view: NSImageView) {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: label)
            ?? NSImage(systemSymbolName: "circle.fill", accessibilityDescription: label)
        view.image = image
        view.symbolConfiguration = .init(pointSize: 10, weight: .medium)
        view.contentTintColor = color
        view.imageScaling = .scaleProportionallyDown
        view.setAccessibilityLabel(label)
    }

    static func label(_ status: TaskDisplayStatus, now: Date, dates: TaskRowModel.DateContext) -> String {
        switch status {
        case .disabled: "Disabled"
        case .waiting: "Waiting"
        case .waitingForNetwork: "Waiting for network"
        case .running(let since): "Running · " + duration(now.timeIntervalSince(since))
        case .finished(let record): record.resultLabel + " · " + when(record.startedAt, in: dates)
        }
    }
}

/// One task: disclosure, status symbol, name · next run · schedule, status and an on/off switch.
@MainActor
final class TaskCell: HoverCell {
    let chevron = NSImageView()
    let statusIcon = NSImageView()
    let titleLabel = NSTextField(labelWithString: "")
    let statusLabel = NSTextField(labelWithString: "")
    let toggle = NSSwitch()
    private var expanded = false
    /// Shared by all task rows (see `statusColumnWidth`), so titles end on one line and nothing shifts as the text changes.
    var statusWidth: CGFloat = TaskCell.maxStatusWidth { didSet { if statusWidth != oldValue { needsLayout = true } } }
    var onToggle: ((Bool) -> Void)?
    static let maxStatusWidth: CGFloat = 180

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        chevron.frame = NSRect(x: 12, y: 9, width: 10, height: 10)
        chevron.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)
        chevron.symbolConfiguration = .init(pointSize: 10, weight: .medium)
        chevron.contentTintColor = .secondaryLabelColor
        statusIcon.frame = NSRect(x: 26, y: 8, width: 12, height: 12)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.usesSingleLineMode = true
        titleLabel.cell?.wraps = false
        titleLabel.cell?.truncatesLastVisibleLine = true
        statusLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        statusLabel.alignment = .right
        statusLabel.lineBreakMode = .byTruncatingHead
        toggle.controlSize = .mini
        toggle.target = self
        toggle.action = #selector(toggled)
        for child in [chevron, statusIcon, titleLabel, statusLabel, toggle] { addSubview(child) }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Name, then the next run (the most useful part), then the schedule, which truncates first.
    static func title(_ model: TaskRowModel) -> NSAttributedString {
        let task = model.task
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let text = NSMutableAttributedString(string: task.name, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: task.enabled ? NSColor.labelColor : NSColor.secondaryLabelColor])
        var detail = ""
        if let retry = model.soonerRetry { detail += " · retry at " + TaskFormat.when(retry.at, in: model.dateContext) }
        else if let next = model.nextRun { detail += " · next " + TaskFormat.when(next, in: model.dateContext) }
        detail += " · " + TaskFormat.schedule(task.schedule)
        text.append(NSAttributedString(string: detail, attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
                                                                    .foregroundColor: NSColor.secondaryLabelColor]))
        text.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: text.length))
        return text
    }

    func configure(_ model: TaskRowModel, expanded: Bool, now: Date = Date()) {
        if self.expanded != expanded {
            self.expanded = expanded
            chevron.frameCenterRotation = expanded ? 90 : 0
        }
        let task = model.task
        TaskFormat.show(TaskFormat.symbolName(model.status), color: TaskFormat.color(model.status),
                        label: TaskFormat.accessibilityName(model.status), in: statusIcon)
        titleLabel.attributedStringValue = Self.title(model)
        setStatusText(TaskFormat.label(model.status, now: now, dates: model.dateContext), for: model)
        statusLabel.textColor = {
            if case .finished(let record) = model.status, record.status.isFailure { return .systemRed }
            if case .running = model.status { return .systemBlue }
            return .secondaryLabelColor
        }()
        toggle.state = task.enabled ? .on : .off
        toggle.toolTip = task.enabled ? "Enabled: runs on schedule. Click to disable." : "Disabled. Click to enable."
        toggle.setAccessibilityLabel("Enable \(task.name)")
        needsLayout = true
    }

    func updateElapsedTime(_ model: TaskRowModel, now: Date) {
        guard case .running = model.status else { return }
        let text = TaskFormat.label(model.status, now: now, dates: model.dateContext)
        guard statusLabel.stringValue != text else { return }
        setStatusText(text, for: model)
    }

    /// One status column for all rows: the widest label, with running tasks measured at their widest elapsed time.
    static func statusColumnWidth(_ models: [TaskRowModel], now: Date = Date()) -> CGFloat {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        let widest = models.flatMap { model -> [String] in
            if case .running = model.status { return ["Running · 59 min 59 s", "Running · 99 h 59 min"] }
            return [TaskFormat.label(model.status, now: now, dates: model.dateContext)]
        }.map { ceil(($0 as NSString).size(withAttributes: [.font: font]).width) + 4 }.max() ?? 0
        return min(maxStatusWidth, widest)
    }

    private func setStatusText(_ text: String, for model: TaskRowModel) {
        statusLabel.stringValue = text
        let summary = model.lastAttempt?.summary.map { "\n" + $0 } ?? ""
        let skip = model.laterSkip.map { "\nThen \($0.resultLabel.lowercased()) · \(TaskFormat.when($0.startedAt, in: model.dateContext))"
            + ($0.summary.map { ": " + $0 } ?? "") } ?? ""
        toolTip = titleLabel.stringValue + "\n" + text + summary + skip + "\nClick to " + (expanded ? "collapse" : "show details")
        setAccessibilityLabel(model.task.name + ", " + text + (expanded ? ", expanded" : ", collapsed"))
    }

    override func layout() {
        super.layout()
        let switchSize = toggle.fittingSize
        toggle.frame = NSRect(x: bounds.width - 12 - switchSize.width, y: (bounds.height - switchSize.height) / 2,
                              width: switchSize.width, height: switchSize.height)
        statusLabel.frame = NSRect(x: toggle.frame.minX - 8 - statusWidth, y: 6, width: statusWidth, height: 16)
        titleLabel.frame = NSRect(x: 42, y: 5, width: max(0, statusLabel.frame.minX - 8 - 42), height: 19)
    }

    @objc private func toggled() { onToggle?(toggle.state == .on) }
}

/// Details under a task row: what runs, where, when; actions; live output; recent history.
@MainActor
final class TaskDetailsCell: NSTableCellView {
    static let tailLines = 8
    static let collapsedHistory = 3
    private let model: TaskRowModel
    private let fullHistory: Bool
    private var fields: [(NSTextField, NSTextField, CGFloat)] = []
    private var buttons: [NSButton] = []
    private let delete = PointerButton(title: "Delete…", target: nil, action: nil)
    private let output = NSTextField(wrappingLabelWithString: "")
    /// Times of log lines in their own column: a truncated line squeezes its spaces, which moved the text after the time.
    private let outputTimes = NSTextField(wrappingLabelWithString: "")
    private var outputHasTimes = false
    private let outputTitle = NSTextField(labelWithString: "")
    private var tail: [String] = []
    private let historyTitle = NSTextField(labelWithString: "")
    private let historyMore = PointerButton(title: "", target: nil, action: nil)
    private var historyRows: [TaskHistoryRow] = []
    var onRun: (() -> Void)?
    var onStop: (() -> Void)?
    var onEdit: (() -> Void)?
    var onDelete: (() -> Void)?
    var onToggleHistory: (() -> Void)?
    override var isFlipped: Bool { true }

    static let mono = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)

    struct Field {
        let title: String
        let value: String
        let mono: Bool
        let toolTip: String
    }

    static func fieldValues(_ model: TaskRowModel) -> [Field] {
        let task = model.task
        let path = task.executionPath
        let defaultPath = path.hasSameUTF8(as: TaskDefinition.defaultPath)
        var values: [Field] = [
            Field(title: task.mode == .shell ? "Shell" : "Command", value: model.commandText, mono: true, toolTip: model.commandText),
            Field(title: "Folder", value: task.workingDirectory, mono: true, toolTip: task.expandedWorkingDirectory),
            Field(title: "PATH", value: defaultPath ? "default (/opt/homebrew/bin:…)" : path, mono: true,
                  toolTip: (defaultPath ? "Default PATH:\n" : "") + path.split(separator: ":", omittingEmptySubsequences: false).joined(separator: "\n")),
        ]
        // What Run now re-approval compares besides the command, so a CLI change is visible here.
        // Plain values are not secrets (validation refuses secret-looking names); Keychain items show references only.
        if !task.environment.isEmpty {
            let lines = task.environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "\n")
            values.append(Field(title: "Environment", value: lines, mono: true, toolTip: lines))
        }
        if !task.keychainEnvironment.isEmpty {
            let lines = TaskKeychain.previewLines(task.keychainEnvironment).joined(separator: "\n")
            values.append(Field(title: "Keychain", value: lines, mono: true, toolTip: lines))
        }
        func plain(_ title: String, _ value: String) -> Field { Field(title: title, value: value, mono: false, toolTip: value) }
        values.append(plain("Schedule", TaskFormat.schedule(task.schedule) + (task.needsNetwork ? " · needs network" : "")
            + (task.keepAwake ? " · keeps awake" : "") + (task.onlyOnACPower ? " · AC only" : "") + " · timeout \(task.timeoutMinutes) min"
            + (task.catchUpLimitHours.map { " · catch up within \($0) h" } ?? "") + (task.retry.map { " · " + $0.summary } ?? "")))
        let next = model.nextRun.map { TaskFormat.when($0, in: model.dateContext) }
        if let retry = model.soonerRetry {
            values.append(plain("Next run", "\(retry.attempt.label) at \(TaskFormat.when(retry.at, in: model.dateContext))" + (next.map { " · then " + $0 } ?? "")))
        } else {
            values.append(plain("Next run", next ?? (task.enabled ? "—" : "Disabled")))
        }
        if let last = model.lastAttempt {
            values.append(plain("Last run", "\(TaskFormat.when(last.startedAt, in: model.dateContext)) · \(TaskFormat.duration(last.duration)) · \(last.resultLabel)"
                + (last.summary.map { " · " + $0 } ?? "")))
        }
        return values
    }

    /// Why Open log / Show in Finder are unavailable, or nil when they work.
    static func logUnavailableReason(_ model: TaskRowModel) -> String? {
        if model.logAvailable { return nil }
        if model.logPath == nil { return "No log yet: the task has not finished a run with a log." }
        if !model.logChecked { return "Checking the log…" }
        return "The log file was removed or can’t be read."
    }

    static func height(for model: TaskRowModel, fullHistory: Bool) -> CGFloat {
        var height: CGFloat = 6
        for field in fieldValues(model) {
            height += max(16, InlineDetailsCell.textHeight(field.value, font: field.mono ? Self.mono : .systemFont(ofSize: 12))) + 4
        }
        height += 4 + 24 + 8
        if !model.tail.isEmpty { height += 16 + 2 + CGFloat(model.tail.count) * 14 + 8 }
        let shown = visibleHistory(model, full: fullHistory).count
        if shown > 0 { height += 16 + 2 + CGFloat(shown) * 16 + (model.history.count > collapsedHistory ? 20 : 0) + 4 }
        return height + 6
    }

    static func visibleHistory(_ model: TaskRowModel, full: Bool) -> [RunRecord] {
        Array(model.history.reversed().prefix(full ? TaskRuntimeState.historyLimit : collapsedHistory))
    }

    init(model: TaskRowModel, fullHistory: Bool) {
        self.model = model
        self.fullHistory = fullHistory
        super.init(frame: .zero)
        for field in Self.fieldValues(model) {
            let label = NSTextField(labelWithString: field.title)
            label.font = .systemFont(ofSize: 11)
            label.textColor = .secondaryLabelColor
            let text = NSTextField(wrappingLabelWithString: field.value)
            text.font = field.mono ? Self.mono : .systemFont(ofSize: 12)
            text.isSelectable = true
            text.lineBreakMode = .byWordWrapping
            text.toolTip = field.toolTip
            let height = max(16, InlineDetailsCell.textHeight(field.value, font: text.font!))
            fields.append((label, text, height))
            addSubview(label)
            addSubview(text)
        }
        let primary = model.canStop
            ? PointerButton(title: "Stop", target: self, action: #selector(stopRun))
            : PointerButton(title: "Run now", target: self, action: #selector(runNow))
        if model.canStop {
            primary.attributedTitle = NSAttributedString(string: "Stop", attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.systemRed])
        }
        primary.isEnabled = model.canStop || model.runPreview != nil
        let log = PointerButton(title: "Open log", target: self, action: #selector(openLog))
        log.isEnabled = model.logAvailable
        let finder = PointerButton(title: "Show in Finder", target: self, action: #selector(revealLog))
        finder.isEnabled = log.isEnabled
        let reason = Self.logUnavailableReason(model)
        log.toolTip = reason ?? model.logPath
        finder.toolTip = reason ?? model.logPath
        let edit = PointerButton(title: "Edit…", target: self, action: #selector(edit))
        buttons = [primary, edit, log, finder]
        delete.target = self
        delete.action = #selector(deleteTask)
        delete.attributedTitle = NSAttributedString(string: delete.title, attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.systemRed])
        for button in buttons + [delete] {
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.font = .systemFont(ofSize: 11)
            addSubview(button)
        }
        outputTitle.stringValue = model.hasLiveOutput ? "Output (live)" : "Output of the last run"
        outputTitle.font = .systemFont(ofSize: 11)
        outputTitle.textColor = .secondaryLabelColor
        for field in [output, outputTimes] {
            field.font = Self.mono
            field.textColor = .secondaryLabelColor
            field.maximumNumberOfLines = Self.tailLines
            field.lineBreakMode = .byTruncatingTail
            field.cell?.wraps = false
            field.isSelectable = true
            field.isHidden = true
        }
        outputTitle.isHidden = true
        addSubview(outputTitle)
        addSubview(outputTimes)
        addSubview(output)
        updateTail(model.tail)
        let visible = Self.visibleHistory(model, full: fullHistory)
        if !visible.isEmpty {
            historyTitle.stringValue = "History (\(model.history.count))"
            historyTitle.font = .systemFont(ofSize: 11)
            historyTitle.textColor = .secondaryLabelColor
            addSubview(historyTitle)
            for record in visible {
                let row = TaskHistoryRow(record, dates: model.dateContext)
                historyRows.append(row)
                addSubview(row)
            }
            if model.history.count > Self.collapsedHistory {
                historyMore.title = fullHistory ? "Show fewer" : "Show all \(model.history.count)"
                historyMore.isBordered = false
                historyMore.attributedTitle = NSAttributedString(string: historyMore.title, attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.linkColor])
                historyMore.target = self
                historyMore.action = #selector(toggleHistory)
                historyMore.alignment = .left
                addSubview(historyMore)
            }
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func updateTail(_ lines: [String]) {
        guard tail != lines else { return }
        let heightChanged = tail.count != lines.count
        let visibilityChanged = tail.isEmpty != lines.isEmpty
        tail = lines
        let columns = Self.outputColumns(lines)
        output.attributedStringValue = columns.text
        outputTimes.attributedStringValue = columns.times
        let hadTimes = outputHasTimes
        outputHasTimes = columns.times.length > 0
        if visibilityChanged {
            outputTitle.isHidden = lines.isEmpty
            output.isHidden = lines.isEmpty
        }
        outputTimes.isHidden = lines.isEmpty || !outputHasTimes
        if heightChanged || hadTimes != outputHasTimes { needsLayout = true }
    }

    /// Log lines read back from a file start with "HH:MM:SS" and " ! " (stderr) or three spaces.
    static func splitTime(_ line: String) -> (time: String, text: String, isError: Bool)? {
        let chars = Array(line.prefix(11))
        guard chars.count == 11, chars[2] == ":", chars[5] == ":",
              [0, 1, 3, 4, 6, 7].allSatisfy({ chars[$0].isASCII && chars[$0].isNumber }) else { return nil }
        let marker = String(chars[8...])
        guard marker == " ! " || marker == "   " else { return nil }
        return (String(chars[..<8]) + (marker == " ! " ? " !" : ""), String(line.dropFirst(11)), marker == " ! ")
    }

    /// The time column (empty when no line has a time) and the text column; stderr lines stand out in orange,
    /// not only by the marker.
    static func outputColumns(_ lines: [String]) -> (times: NSAttributedString, text: NSAttributedString) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let times = NSMutableAttributedString()
        let text = NSMutableAttributedString()
        let split = lines.map(splitTime)
        let hasTimes = split.contains { $0 != nil }
        for (index, line) in lines.enumerated() {
            let parts = split[index]
            let isError = parts?.isError ?? false
            let attributes: [NSAttributedString.Key: Any] = [.font: mono, .paragraphStyle: paragraph,
                                                             .foregroundColor: isError ? NSColor.systemOrange : NSColor.secondaryLabelColor]
            let separator = index > 0 ? "\n" : ""
            if hasTimes { times.append(NSAttributedString(string: separator + (parts?.time ?? ""), attributes: attributes)) }
            text.append(NSAttributedString(string: separator + (parts?.text ?? line), attributes: attributes))
        }
        return (times, text)
    }

    static func outputText(_ lines: [String]) -> NSAttributedString { outputColumns(lines).text }

    /// Where the text starts after the time: as before, eleven monospaced characters.
    static let outputTimeWidth = ceil(("00:00:00 ! " as NSString).size(withAttributes: [.font: mono]).width)

    override func layout() {
        super.layout()
        var y: CGFloat = 6
        for field in fields {
            field.0.frame = NSRect(x: 62, y: y, width: 66, height: 16)
            field.1.frame = NSRect(x: 134, y: y, width: max(0, bounds.width - 146), height: field.2)
            y += field.2 + 4
        }
        y += 4
        var x: CGFloat = 62
        for button in buttons {
            let width = ceil(button.fittingSize.width)
            button.frame = NSRect(x: x, y: y, width: width, height: 24)
            x += width + 8
        }
        let deleteWidth = max(82, ceil(delete.fittingSize.width))
        delete.frame = NSRect(x: bounds.width - 12 - deleteWidth, y: y, width: deleteWidth, height: 24)
        y += 24 + 8
        if !tail.isEmpty {
            outputTitle.frame = NSRect(x: 62, y: y, width: 300, height: 16)
            y += 18
            let height = CGFloat(tail.count) * 14
            let textX: CGFloat = outputHasTimes ? 62 + Self.outputTimeWidth : 62
            outputTimes.frame = NSRect(x: 62, y: y, width: Self.outputTimeWidth, height: height)
            output.frame = NSRect(x: textX, y: y, width: max(0, bounds.width - 12 - textX), height: height)
            y += height + 8
        }
        if historyTitle.superview != nil {
            historyTitle.frame = NSRect(x: 62, y: y, width: 300, height: 16)
            y += 18
            for row in historyRows {
                row.frame = NSRect(x: 62, y: y, width: max(0, bounds.width - 74), height: 16)
                y += 16
            }
            if historyMore.superview != nil { historyMore.frame = NSRect(x: 62, y: y + 1, width: 140, height: 18) }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.withAlphaComponent(0.55).setFill()
        NSBezierPath(roundedRect: NSRect(x: 58, y: 0, width: max(0, bounds.width - 66), height: bounds.height), xRadius: 6, yRadius: 6).fill()
    }

    private var logPath: String? { model.logPath }
    @objc private func runNow() { onRun?() }
    @objc private func stopRun() { onStop?() }
    @objc private func edit() { onEdit?() }
    @objc private func deleteTask() { onDelete?() }
    @objc private func toggleHistory() { onToggleHistory?() }
    @objc private func openLog() {
        guard let logPath else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: logPath))
    }
    @objc private func revealLog() {
        guard let logPath else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: logPath)])
    }
}

/// One history entry in fixed columns: symbol | result | started | duration | exit or signal | trigger.
@MainActor
final class TaskHistoryRow: NSView {
    /// Column origins after the symbol; widths fit the longest English labels at 11 pt.
    static let columns: [CGFloat] = [16, 120, 222, 298, 362]
    let icon = NSImageView()
    let labels: [NSTextField]
    override var isFlipped: Bool { true }

    init(_ record: RunRecord, dates: TaskRowModel.DateContext) {
        let started = TaskFormat.when(record.startedAt, in: dates)
        let duration = record.status == .skipped ? "—" : TaskFormat.duration(record.duration)
        let code = record.exitCode.map { "exit \($0)" } ?? record.signal.map { "signal \($0)" } ?? "—"
        let trigger = record.trigger == .scheduled ? "" : record.trigger.label(retry: record.retry)
        let values = [record.resultLabel, started, duration, code, trigger]
        labels = values.map { value in
            let label = NSTextField(labelWithString: value)
            label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            label.textColor = .labelColor
            label.lineBreakMode = .byTruncatingTail
            return label
        }
        super.init(frame: .zero)
        labels[0].textColor = record.status.isFailure ? .systemRed : .labelColor
        for index in 2...4 { labels[index].textColor = .secondaryLabelColor }
        TaskFormat.show(TaskFormat.symbolName(record.status), color: TaskFormat.color(record.status), label: record.resultLabel, in: icon)
        addSubview(icon)
        for label in labels { addSubview(label) }
        let line = values.filter { !$0.isEmpty }.joined(separator: " · ")
        toolTip = [line, record.summary, record.logPath].compactMap { $0 }.joined(separator: "\n")
        setAccessibilityElement(true)
        setAccessibilityRole(.row)
        setAccessibilityLabel(line)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var text: String { labels.map(\.stringValue).filter { !$0.isEmpty }.joined(separator: " · ") }

    override func layout() {
        super.layout()
        icon.frame = NSRect(x: 0, y: 2, width: 12, height: 12)
        for (index, label) in labels.enumerated() {
            let x = Self.columns[index]
            let end = index + 1 < Self.columns.count ? Self.columns[index + 1] - 8 : bounds.width
            label.frame = NSRect(x: x, y: 0, width: max(0, min(end, bounds.width) - x), height: 16)
        }
    }
}

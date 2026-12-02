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
    let dateContext: DateContext

    @MainActor
    init(_ task: TaskDefinition, scheduler: TaskScheduler, expanded: Bool, dateContext: DateContext, command: TaskPreviewResolver.Command? = nil, logPreview: (LogReference) -> TaskStore.LogPreview? = { _ in nil }) {
        self.task = task
        self.dateContext = dateContext
        status = scheduler.status(task.id)
        nextRun = scheduler.nextRun(task.id)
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
        let preview = expanded ? command.map { TaskRunPreview(task: task, argv: $0.argv) } : nil
        runPreview = preview
        commandText = expanded ? preview.map { $0.argv.map(LiveTaskProcess.quoted).joined(separator: " ") }
            ?? "Resolving executable…" : ""
        tail = liveTail ?? log?.lines ?? []
    }
}

enum TaskFormat {
    static func when(_ date: Date, in context: TaskRowModel.DateContext) -> String {
        let calendar = context.calendar
        let day = calendar.startOfDay(for: date)
        let days = calendar.dateComponents([.day], from: context.day, to: day).day
        let formatter = DateFormatter()
        formatter.locale = context.locale
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.timeStyle = .short
        let time = formatter.string(from: date)
        switch days {
        case 0: return time
        case 1: return "tomorrow " + time
        case -1: return "yesterday " + time
        default:
            formatter.setLocalizedDateFormatFromTemplate(abs(days ?? 6) < 6 ? "EEE" : "MMMd")
            return formatter.string(from: date) + " " + time
        }
    }

    static func duration(_ seconds: TimeInterval) -> String {
        guard let value = RunRecord.displaySeconds(seconds) else { return "—" }
        if value < 60 { return "\(value) s" }
        if value < 3600 { return String(format: "%d:%02d", value / 60, value % 60) }
        return String(format: "%d:%02d:%02d", value / 3600, value % 3600 / 60, value % 60)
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

/// One task: disclosure, status dot, name, schedule · next run, status and an on/off switch.
@MainActor
final class TaskCell: HoverCell {
    let chevron = NSImageView()
    let titleLabel = NSTextField(labelWithString: "")
    let statusLabel = NSTextField(labelWithString: "")
    let toggle = NSSwitch()
    private var dotColor: NSColor = .secondaryLabelColor
    private var expanded = false
    var onToggle: ((Bool) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        chevron.frame = NSRect(x: 12, y: 9, width: 10, height: 10)
        chevron.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)
        chevron.symbolConfiguration = .init(pointSize: 10, weight: .medium)
        chevron.contentTintColor = .secondaryLabelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        statusLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        statusLabel.alignment = .right
        statusLabel.lineBreakMode = .byTruncatingHead
        toggle.controlSize = .mini
        toggle.target = self
        toggle.action = #selector(toggled)
        for child in [chevron, titleLabel, statusLabel, toggle] { addSubview(child) }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ model: TaskRowModel, expanded: Bool, now: Date = Date()) {
        if self.expanded != expanded {
            self.expanded = expanded
            chevron.frameCenterRotation = expanded ? 90 : 0
        }
        let task = model.task
        dotColor = TaskFormat.color(model.status)
        let text = NSMutableAttributedString(string: task.name, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: task.enabled ? NSColor.labelColor : NSColor.secondaryLabelColor])
        var detail = " · " + task.schedule.summary
        if let next = model.nextRun { detail += " · next " + TaskFormat.when(next, in: model.dateContext) }
        text.append(NSAttributedString(string: detail, attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]))
        titleLabel.attributedStringValue = text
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
        needsDisplay = true
    }

    func updateElapsedTime(_ model: TaskRowModel, now: Date) {
        guard case .running = model.status else { return }
        let text = TaskFormat.label(model.status, now: now, dates: model.dateContext)
        guard statusLabel.stringValue != text else { return }
        let previousWidth = statusLabel.intrinsicContentSize.width
        setStatusText(text, for: model)
        if statusLabel.intrinsicContentSize.width != previousWidth { needsLayout = true }
    }

    private func setStatusText(_ text: String, for model: TaskRowModel) {
        statusLabel.stringValue = text
        let summary = model.lastAttempt?.summary.map { "\n" + $0 } ?? ""
        toolTip = titleLabel.stringValue + "\n" + text + summary + "\nClick to " + (expanded ? "collapse" : "show details")
        setAccessibilityLabel(model.task.name + ", " + text + (expanded ? ", expanded" : ", collapsed"))
    }

    override func layout() {
        super.layout()
        let switchSize = toggle.fittingSize
        toggle.frame = NSRect(x: bounds.width - 12 - switchSize.width, y: (bounds.height - switchSize.height) / 2,
                              width: switchSize.width, height: switchSize.height)
        let measured = (statusLabel.stringValue as NSString).size(withAttributes: [.font: statusLabel.font!]).width
        let statusWidth = min(180, ceil(measured) + 4)
        statusLabel.frame = NSRect(x: toggle.frame.minX - 8 - statusWidth, y: 6, width: statusWidth, height: 16)
        titleLabel.frame = NSRect(x: 42, y: 5, width: max(0, statusLabel.frame.minX - 8 - 42), height: 19)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        dotColor.setFill()
        NSBezierPath(ovalIn: NSRect(x: 28, y: 10.5, width: 7, height: 7)).fill()
    }

    @objc private func toggled() { onToggle?(toggle.state == .on) }
}

/// Details under a task row: what runs, where, when; actions; live output; recent history.
@MainActor
final class TaskDetailsCell: NSTableCellView {
    static let tailLines = 8
    static let collapsedHistory = 5
    private let model: TaskRowModel
    private let fullHistory: Bool
    private var fields: [(NSTextField, NSTextField, CGFloat)] = []
    private var buttons: [NSButton] = []
    private let delete = PointerButton(title: "Delete…", target: nil, action: nil)
    private let output = NSTextField(wrappingLabelWithString: "")
    private let outputTitle = NSTextField(labelWithString: "")
    private var tail: [String] = []
    private let historyTitle = NSTextField(labelWithString: "")
    private let historyMore = PointerButton(title: "", target: nil, action: nil)
    private var historyRows: [NSTextField] = []
    var onRun: (() -> Void)?
    var onStop: (() -> Void)?
    var onEdit: (() -> Void)?
    var onDelete: (() -> Void)?
    var onToggleHistory: (() -> Void)?
    override var isFlipped: Bool { true }

    static let mono = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)

    static func fieldValues(_ model: TaskRowModel) -> [(String, String, Bool)] {
        let task = model.task
        var values: [(String, String, Bool)] = [
            ("Command", model.commandText + (task.mode == .shell ? "   (via zsh)" : ""), true),
            ("Folder", task.workingDirectory, false),
            ("PATH", task.executionPath, false),
            ("Schedule", task.schedule.summary + (task.needsNetwork ? " · needs network" : "") + " · timeout \(task.timeoutMinutes) min"
                + (task.catchUpLimitHours.map { " · catch up within \($0) h" } ?? ""), false),
            ("Next run", model.nextRun.map { TaskFormat.when($0, in: model.dateContext) } ?? (task.enabled ? "—" : "Disabled"), false)
        ]
        if let last = model.lastAttempt {
            values.append(("Last run", "\(TaskFormat.when(last.startedAt, in: model.dateContext)) · \(TaskFormat.duration(last.duration)) · \(last.resultLabel)"
                + (last.summary.map { " · " + $0 } ?? ""), false))
        }
        return values
    }

    static func height(for model: TaskRowModel, fullHistory: Bool) -> CGFloat {
        var height: CGFloat = 6
        for (_, value, mono) in fieldValues(model) {
            height += max(16, InlineDetailsCell.textHeight(value, font: mono ? Self.mono : .systemFont(ofSize: 12))) + 4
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
        for (title, value, mono) in Self.fieldValues(model) {
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: 11)
            label.textColor = .secondaryLabelColor
            let text = NSTextField(wrappingLabelWithString: value)
            text.font = mono ? Self.mono : .systemFont(ofSize: 12)
            text.isSelectable = true
            text.lineBreakMode = .byWordWrapping
            text.toolTip = value
            let height = max(16, InlineDetailsCell.textHeight(value, font: text.font!))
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
        output.font = Self.mono
        output.textColor = .secondaryLabelColor
        output.maximumNumberOfLines = Self.tailLines
        output.lineBreakMode = .byTruncatingTail
        output.cell?.wraps = false
        output.isSelectable = true
        outputTitle.isHidden = true
        output.isHidden = true
        addSubview(outputTitle)
        addSubview(output)
        updateTail(model.tail)
        let visible = Self.visibleHistory(model, full: fullHistory)
        if !visible.isEmpty {
            historyTitle.stringValue = "History (\(model.history.count))"
            historyTitle.font = .systemFont(ofSize: 11)
            historyTitle.textColor = .secondaryLabelColor
            addSubview(historyTitle)
            for record in visible {
                let row = NSTextField(labelWithString: "")
                let text = NSMutableAttributedString(string: "● ", attributes: [.foregroundColor: TaskFormat.color(record.status), .font: NSFont.systemFont(ofSize: 9)])
                let started = TaskFormat.when(record.startedAt, in: model.dateContext)
                let code = record.exitCode.map { "exit \($0)" } ?? record.signal.map { "signal \($0)" } ?? "—"
                let line = "\(record.resultLabel)  ·  \(started)  ·  \(record.status == .skipped ? "—" : TaskFormat.duration(record.duration))  ·  \(code)"
                    + (record.trigger == .catchUp ? "  ·  catch-up" : record.trigger == .manual ? "  ·  manual" : "")
                text.append(NSAttributedString(string: line, attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular), .foregroundColor: NSColor.labelColor]))
                row.attributedStringValue = text
                row.lineBreakMode = .byTruncatingTail
                row.toolTip = [line, record.summary, record.logPath].compactMap { $0 }.joined(separator: "\n")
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
        output.stringValue = lines.joined(separator: "\n")
        if visibilityChanged {
            outputTitle.isHidden = lines.isEmpty
            output.isHidden = lines.isEmpty
        }
        if heightChanged { needsLayout = true }
    }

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
            output.frame = NSRect(x: 62, y: y, width: max(0, bounds.width - 74), height: height)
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

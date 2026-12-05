import AppKit

private enum TaskEditorText {
    static func normalizedLines(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    static func escape(_ value: String) -> String {
        var result = ""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    static func unescape(_ value: Substring) -> String {
        var result = ""
        var escaped = false
        for scalar in value.unicodeScalars {
            if escaped {
                switch scalar {
                case "\\": result += "\\"
                case "n": result += "\n"
                case "r": result += "\r"
                case "t": result += "\t"
                default:
                    result += "\\"
                    result.unicodeScalars.append(scalar)
                }
                escaped = false
            } else if scalar == "\\" {
                escaped = true
            } else {
                result.unicodeScalars.append(scalar)
            }
        }
        if escaped { result += "\\" }
        return result
    }
}

private final class TaskEditorFormView: NSView {
    override var isFlipped: Bool { true }
}

/// Add / edit form. Shows exactly what will run, as whom, where, with which PATH, before saving.
@MainActor
final class TaskEditorController: NSViewController, NSTextFieldDelegate, NSTextViewDelegate {
    private var task: TaskDefinition
    private let isNew: Bool
    private var initialForm: TaskDefinition?
    private var initialArguments = ""
    private var initialEnvironment = ""
    private var initialKeychain = ""
    private let previewResolver: TaskPreviewResolver
    private var previewContent: PreviewContent?
    var onSave: ((TaskDefinition, TaskDefinition?) async throws -> Void)?
    /// After "Save and Run" saved: the saved form and the argv shown under "Will run".
    var onRunAfterSave: ((TaskDefinition, [String]) -> Void)?
    private var saveInFlight = false
    var canDismiss: Bool { !saveInFlight }
    var onClose: (() -> Void)?

    let name = NSTextField()
    let mode = NSSegmentedControl(labels: ["Executable + arguments", "Shell command (zsh -c)"], trackingMode: .selectOne, target: nil, action: nil)
    let executable = NSTextField()
    let arguments = TaskEditorController.textView()
    let script = TaskEditorController.textView()
    let folder = NSTextField()
    let kind = NSPopUpButton()
    let every = NSTextField()
    let unit = NSPopUpButton()
    let time = NSDatePicker()
    var weekdays: [NSButton] = []
    let network = NSButton(checkboxWithTitle: "Needs network: after waking, wait up to 60 s for a connection", target: nil, action: nil)
    let timeout = NSTextField()
    let limitEnabled = NSButton(checkboxWithTitle: "Don't catch up if overdue by more than", target: nil, action: nil)
    let limit = NSTextField()
    let onClock = NSButton(checkboxWithTitle: "On the clock", target: nil, action: nil)
    let retryEnabled = NSButton(checkboxWithTitle: "Retry on failure:", target: nil, action: nil)
    let retryCount = NSTextField()
    let retryDelay = NSTextField()
    let path = NSTextField()
    let environment = TaskEditorController.textView()
    // Power and Keychain options.
    let keepAwake = NSButton(checkboxWithTitle: "Keep Mac awake while running", target: nil, action: nil)
    let acOnly = NSButton(checkboxWithTitle: "Only on AC power (skip on battery)", target: nil, action: nil)
    let keychain = TaskEditorController.textView()
    let preview = TaskEditorController.textView()
    let errors = NSTextField(wrappingLabelWithString: "")
    /// Shown when a direct-mode argument starts with ~: without a shell it reaches the program literally.
    let tildeWarning = NSTextField(wrappingLabelWithString: "")
    let expandTilde = PointerButton(title: "Expand ~", target: nil, action: nil)
    private var tildeRow: NSStackView!
    private let saveButton = PointerButton(title: "", target: nil, action: nil)
    let saveAndRunButton = PointerButton(title: "Save and Run", target: nil, action: nil)
    private var environmentHeight: NSLayoutConstraint!
    private let cancelButton = PointerButton(title: "Cancel", target: nil, action: nil)
    private var pickerButtons: [NSButton] = []
    private var contentHeightLimit: NSLayoutConstraint!
    private var executableRow: NSGridRow!
    private var argumentsRow: NSGridRow!
    private var scriptRow: NSGridRow!
    private var intervalRow: NSGridRow!
    private var timeRow: NSGridRow!
    private var weekdayRow: NSGridRow!

    init(task: TaskDefinition?, defaultFolder: String = NSHomeDirectory(), previewResolver: TaskPreviewResolver? = nil) {
        self.previewResolver = previewResolver ?? TaskPreviewResolver()
        isNew = task == nil
        self.task = task ?? TaskDefinition(name: "", workingDirectory: defaultFolder, schedule: .daily(hour: 12, minute: 0))
        super.init(nibName: nil, bundle: nil)
        title = isNew ? "New Task" : "Edit Task"
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    static func textView() -> NSTextView {
        let view = NSTextView()
        view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        view.isRichText = false
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.textContainerInset = NSSize(width: 2, height: 4)
        return view
    }

    private func scrolled(_ textView: NSTextView, height: CGFloat) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let heightConstraint = scroll.heightAnchor.constraint(equalToConstant: height)
        heightConstraint.isActive = true
        if textView === environment { environmentHeight = heightConstraint }
        scroll.widthAnchor.constraint(equalToConstant: 380).isActive = true
        textView.minSize = NSSize(width: 0, height: height)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.delegate = self
        return scroll
    }

    private func label(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.alignment = .right
        label.font = .systemFont(ofSize: 12)
        return label
    }

    private func note(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        return label
    }

    private func withButton(_ field: NSTextField, _ title: String, _ action: Selector) -> NSStackView {
        let button = PointerButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        button.controlSize = .small
        pickerButtons.append(button)
        let stack = NSStackView(views: [field, button])
        stack.spacing = 8
        field.widthAnchor.constraint(equalToConstant: 300).isActive = true
        return stack
    }

    override func loadView() {
        for field in [name, executable, folder, every, timeout, limit, path, retryCount, retryDelay] {
            field.delegate = self
            field.font = .systemFont(ofSize: 12)
        }
        executable.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        path.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        name.placeholderString = "Daily task"
        executable.placeholderString = "gh   or   /opt/homebrew/bin/age"
        path.placeholderString = TaskDefinition.defaultPath
        path.lineBreakMode = .byTruncatingMiddle
        mode.target = self
        mode.action = #selector(changed)
        kind.addItems(withTitles: ["Every…", "Daily", "On selected days"])
        kind.target = self
        kind.action = #selector(changed)
        unit.addItems(withTitles: ["minutes", "hours"])
        unit.target = self
        unit.action = #selector(changed)
        time.datePickerStyle = .textFieldAndStepper
        time.datePickerElements = .hourMinute
        time.target = self
        time.action = #selector(changed)
        let symbols = Calendar.current.shortWeekdaySymbols
        // Monday first; values are Calendar weekdays (1 = Sunday).
        weekdays = [2, 3, 4, 5, 6, 7, 1].map { day in
            let button = NSButton(checkboxWithTitle: symbols[day - 1], target: self, action: #selector(changed))
            button.tag = day
            return button
        }
        for button in [network, limitEnabled, keepAwake, acOnly, onClock, retryEnabled] { button.target = self; button.action = #selector(changed) }
        retryCount.widthAnchor.constraint(equalToConstant: 36).isActive = true
        retryDelay.widthAnchor.constraint(equalToConstant: 36).isActive = true
        retryEnabled.toolTip = "After a run ends Failed or Could not start, try again (1–5 times, 1–60 minutes apart). "
            + "A regular run, Run now, disabling the task or editing its command cancels the remaining retries."
        every.widthAnchor.constraint(equalToConstant: 60).isActive = true
        timeout.widthAnchor.constraint(equalToConstant: 60).isActive = true
        limit.widthAnchor.constraint(equalToConstant: 60).isActive = true
        name.widthAnchor.constraint(equalToConstant: 380).isActive = true
        path.widthAnchor.constraint(equalToConstant: 380).isActive = true
        preview.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        preview.isEditable = false
        preview.isSelectable = true
        preview.drawsBackground = false
        preview.textContainerInset = .zero
        preview.textContainer?.lineFragmentPadding = 0
        errors.textColor = .systemRed
        errors.font = .systemFont(ofSize: 11)
        errors.preferredMaxLayoutWidth = 380
        errors.maximumNumberOfLines = 4
        errors.lineBreakMode = .byTruncatingTail

        let intervalStack = NSStackView(views: [every, unit, onClock])
        let retryStack = NSStackView(views: [retryEnabled, retryCount, note("times,"), retryDelay, note("min apart")])
        let timeoutStack = NSStackView(views: [timeout, note("minutes")])
        let limitStack = NSStackView(views: [limitEnabled, limit, note("hours")])
        let weekdayStack = NSStackView(views: weekdays)
        weekdayStack.spacing = 6
        let argumentsScroll = scrolled(arguments, height: 54)
        let argumentsHelp = note(#"One per line. Use \e for an empty argument, \n for newline, and \\ for backslash."#)
        argumentsHelp.preferredMaxLayoutWidth = 380
        tildeWarning.font = .systemFont(ofSize: 11)
        tildeWarning.textColor = .systemOrange
        tildeWarning.preferredMaxLayoutWidth = 290
        expandTilde.bezelStyle = .rounded
        expandTilde.controlSize = .small
        expandTilde.target = self
        expandTilde.action = #selector(expandTildeInArguments)
        expandTilde.toolTip = "Replace a leading ~ in arguments with \(NSHomeDirectory())"
        tildeRow = NSStackView(views: [tildeWarning, expandTilde])
        tildeRow.alignment = .firstBaseline
        tildeRow.spacing = 8
        tildeRow.isHidden = true
        let argumentsStack = NSStackView(views: [argumentsScroll, tildeRow, argumentsHelp])
        argumentsStack.orientation = .vertical
        argumentsStack.alignment = .leading
        argumentsStack.spacing = 2
        arguments.toolTip = #"Escapes: \\ backslash, \n newline, \r carriage return, \t tab, \e empty argument."#
        let scriptScroll = scrolled(script, height: 54)
        let environmentScroll = scrolled(environment, height: Self.environmentHeight(lines: 1))
        let keychainScroll = scrolled(keychain, height: Self.environmentHeight(lines: 2))
        keychain.toolTip = "Each line: NAME=service/account of a generic password in your login Keychain. The value is read when the task starts and is passed only to the command."
        let keychainHelp = note("One NAME=service/account per line (the account is after the last /). Values are read at launch and never saved. Create an item with: security add-generic-password -s <service> -a <account> -w")
        keychainHelp.preferredMaxLayoutWidth = 380
        let previewScroll = scrolled(preview, height: 112)
        previewScroll.borderType = .noBorder
        previewScroll.drawsBackground = false
        preview.delegate = nil

        let grid = NSGridView(views: [
            [label("Name"), name],
            [label("Command"), mode],
            [label("Executable"), withButton(executable, "Choose…", #selector(chooseExecutable))],
            [label("Arguments"), argumentsStack],
            [label("Shell command"), scriptScroll],
            [label("Folder"), withButton(folder, "Choose…", #selector(chooseFolder))],
            [label("Schedule"), kind],
            [label("Every"), intervalStack],
            [label("At"), time],
            [label("Days"), weekdayStack],
            [NSGridCell.emptyContentView, retryStack],
            [label("Options"), network],
            [NSGridCell.emptyContentView, limitStack],
            [NSGridCell.emptyContentView, keepAwake],
            [NSGridCell.emptyContentView, acOnly],
            [label("Timeout"), timeoutStack],
            [label("PATH"), path],
            [label("Environment"), environmentScroll],
            [NSGridCell.emptyContentView, note(#"One KEY=value per line. Escape values with \n, \r, \t, or \\. Read secrets from Keychain or a protected file."#)],
            [label("Secrets from\nKeychain"), keychainScroll],
            [NSGridCell.emptyContentView, keychainHelp],
            [label("Will run"), previewScroll],
            [NSGridCell.emptyContentView, errors]
        ])
        grid.rowSpacing = 8
        grid.columnSpacing = 10
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        executableRow = grid.row(at: 2)
        argumentsRow = grid.row(at: 3)
        scriptRow = grid.row(at: 4)
        intervalRow = grid.row(at: 7)
        timeRow = grid.row(at: 8)
        weekdayRow = grid.row(at: 9)
        for view in [argumentsStack, scriptScroll, environmentScroll, keychainScroll, previewScroll] as [NSView] {
            grid.cell(for: view)?.row?.yPlacement = .top
        }
        argumentsRow.cell(at: 0).yPlacement = .top

        cancelButton.target = self
        cancelButton.action = #selector(cancel)
        cancelButton.keyEquivalent = "\u{1b}"
        saveButton.title = isNew ? "Add Task" : "Save"
        saveButton.target = self
        saveButton.action = #selector(saveTask)
        saveButton.keyEquivalent = "\r"
        saveAndRunButton.target = self
        saveAndRunButton.action = #selector(saveAndRun)
        saveAndRunButton.toolTip = "Save, then run the command shown under “Will run” once"
        let buttons = NSStackView(views: [cancelButton, saveAndRunButton, saveButton])
        let root = UIBackgroundView()
        let form = TaskEditorFormView()
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = form
        let clip = scroll.contentView
        form.addSubview(grid)
        root.addSubview(scroll)
        root.addSubview(buttons)
        for child in [grid, form, scroll, buttons] as [NSView] { child.translatesAutoresizingMaskIntoConstraints = false }

        let naturalHeight = scroll.heightAnchor.constraint(equalTo: form.heightAnchor)
        naturalHeight.priority = .defaultLow
        contentHeightLimit = root.heightAnchor.constraint(lessThanOrEqualToConstant: 0)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: form.topAnchor, constant: 16),
            grid.leadingAnchor.constraint(equalTo: form.leadingAnchor, constant: 16),
            grid.trailingAnchor.constraint(lessThanOrEqualTo: form.trailingAnchor, constant: -16),
            grid.bottomAnchor.constraint(equalTo: form.bottomAnchor),
            form.topAnchor.constraint(equalTo: clip.topAnchor),
            form.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            form.widthAnchor.constraint(equalTo: clip.widthAnchor),
            scroll.topAnchor.constraint(equalTo: root.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            naturalHeight,
            buttons.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 12),
            buttons.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            buttons.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
            root.widthAnchor.constraint(equalToConstant: 540)
        ])
        view = root
        loadForm()
    }

    func constrainHeight(to height: CGFloat) {
        _ = view
        contentHeightLimit.constant = height
        contentHeightLimit.isActive = true
    }

    private func showError(_ message: String) {
        errors.stringValue = message
        view.layoutSubtreeIfNeeded()
        errors.scrollToVisible(errors.bounds)
    }

    private func loadForm() {
        fill()
        initialArguments = arguments.string
        initialEnvironment = environment.string
        initialKeychain = keychain.string
        initialForm = formValue()
        changed()
    }

    private func fill() {
        name.stringValue = task.name
        mode.selectedSegment = task.mode == .shell ? 1 : 0
        executable.stringValue = task.executable
        arguments.string = task.arguments.map { $0.isEmpty ? #"\e"# : TaskEditorText.escape($0) }.joined(separator: "\n")
        script.string = task.script
        folder.stringValue = task.workingDirectory
        var hour = 12, minute = 0
        onClock.state = .off
        switch task.schedule {
        case .interval(let minutes, let aligned):
            kind.selectItem(at: 0)
            onClock.state = aligned ? .on : .off
            if minutes % 60 == 0 { every.stringValue = String(minutes / 60); unit.selectItem(at: 1) }
            else { every.stringValue = String(minutes); unit.selectItem(at: 0) }
        case .daily(let h, let m):
            kind.selectItem(at: 1); hour = h; minute = m
        case .weekly(let days, let h, let m):
            kind.selectItem(at: 2); hour = h; minute = m
            for button in weekdays { button.state = days.contains(button.tag) ? .on : .off }
        }
        if every.stringValue.isEmpty { every.stringValue = "60"; unit.selectItem(at: 0) }
        if weekdays.allSatisfy({ $0.state == .off }) { for button in weekdays where (2...6).contains(button.tag) { button.state = .on } }
        var components = DateComponents()
        components.hour = hour
        components.minute = minute
        time.dateValue = Calendar.current.date(from: components) ?? Date()
        network.state = task.needsNetwork ? .on : .off
        timeout.stringValue = String(task.timeoutMinutes)
        limitEnabled.state = task.catchUpLimitHours == nil ? .off : .on
        limit.stringValue = String(task.catchUpLimitHours ?? 12)
        retryEnabled.state = task.retry == nil ? .off : .on
        retryCount.stringValue = String(task.retry?.count ?? 3)
        retryDelay.stringValue = String(task.retry?.delayMinutes ?? 5)
        path.stringValue = task.path ?? ""
        environment.string = task.environment.sorted { $0.key < $1.key }
            .map { "\($0.key)=\(TaskEditorText.escape($0.value))" }.joined(separator: "\n")
        keepAwake.state = task.keepAwake ? .on : .off
        acOnly.state = task.onlyOnACPower ? .on : .off
        keychain.string = TaskKeychain.editorText(task.keychainEnvironment)
    }

    /// The definition as currently entered.
    func current() -> TaskDefinition {
        let entered = formValue()
        guard let initialForm else { return entered }
        return entered.applyingEditorChanges(since: initialForm, to: task)
    }

    private func formValue() -> TaskDefinition {
        var result = task
        result.name = name.stringValue.trimmingCharacters(in: .whitespaces)
        result.mode = mode.selectedSegment == 1 ? .shell : .direct
        result.executable = executable.stringValue.trimmingCharacters(in: .whitespaces)
        if !arguments.string.hasSameUTF8(as: initialArguments) {
            var lines = TaskEditorText.normalizedLines(arguments.string).split(separator: "\n", omittingEmptySubsequences: false)
            while lines.last?.isEmpty == true { lines.removeLast() }
            result.arguments = lines.map { $0 == #"\e"# ? "" : TaskEditorText.unescape($0) }
        }
        result.script = script.string
        result.workingDirectory = folder.stringValue.trimmingCharacters(in: .whitespaces)
        let components = Calendar.current.dateComponents([.hour, .minute], from: time.dateValue)
        let hour = components.hour ?? 12, minute = components.minute ?? 0
        switch kind.indexOfSelectedItem {
        case 0:
            let minutes = enteredIntervalMinutes
            // A checked box that cannot apply is shown disabled and ignored.
            result.schedule = .interval(minutes: minutes, alignToClock: onClock.state == .on && TaskSchedule.canAlign(minutes: minutes))
        case 1: result.schedule = .daily(hour: hour, minute: minute)
        default: result.schedule = .weekly(weekdays: weekdays.filter { $0.state == .on }.map(\.tag).sorted(), hour: hour, minute: minute)
        }
        result.needsNetwork = network.state == .on
        result.timeoutMinutes = Int(timeout.stringValue) ?? 0
        result.catchUpLimitHours = limitEnabled.state == .on ? (Int(limit.stringValue) ?? 0) : nil
        result.retry = retryEnabled.state == .on
            ? TaskRetryPolicy(count: Int(retryCount.stringValue) ?? 0, delayMinutes: Int(retryDelay.stringValue) ?? 0) : nil
        let pathValue = path.stringValue.trimmingCharacters(in: .whitespaces)
        result.path = pathValue.isEmpty ? nil : pathValue
        if !environment.string.hasSameUTF8(as: initialEnvironment) {
            var variables: [String: String] = [:]
            for line in TaskEditorText.normalizedLines(environment.string).split(separator: "\n") where !line.trimmingCharacters(in: .whitespaces).isEmpty {
                let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                variables[String(parts[0]).trimmingCharacters(in: .whitespaces)] = parts.count > 1 ? TaskEditorText.unescape(parts[1]) : ""
            }
            result.environment = variables
        }
        result.keepAwake = keepAwake.state == .on
        result.onlyOnACPower = acOnly.state == .on
        if !keychain.string.hasSameUTF8(as: initialKeychain) {
            result.keychainEnvironment = TaskKeychain.parseEditorLines(keychain.string)
        }
        return result
    }

    /// The interval in the Every… fields, or 0 when it is out of range.
    private var enteredIntervalMinutes: Int {
        let multiplier = unit.indexOfSelectedItem == 1 ? 60 : 1
        let count = Int(every.stringValue) ?? 0
        return (1...(TaskSchedule.maxIntervalMinutes / multiplier)).contains(count) ? count * multiplier : 0
    }

    /// Controls whose availability depends on other fields.
    private func updateDependentControls() {
        limit.isEnabled = !saveInFlight && limitEnabled.state == .on
        retryCount.isEnabled = !saveInFlight && retryEnabled.state == .on
        retryDelay.isEnabled = retryCount.isEnabled
        let minutes = enteredIntervalMinutes
        let alignable = TaskSchedule.canAlign(minutes: minutes)
        onClock.isEnabled = !saveInFlight && alignable
        let tip = alignable
            ? "Run at multiples of the interval counted from midnight, e.g. every 15 min at :00, :15, :30 and :45."
            : TaskSchedule.alignmentProblem
        if onClock.toolTip != tip { onClock.toolTip = tip }
    }

    private struct PreviewContent: Equatable {
        let command: TaskPreviewResolver.Command?
        let executable: String
        let folder: String
        let path: String
        let environmentKeys: [String]
        let keychainLines: [String]
        let hasEmbeddedNUL: Bool

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.hasEmbeddedNUL == rhs.hasEmbeddedNUL && lhs.command == rhs.command &&
                lhs.executable.hasSameUTF8(as: rhs.executable) && lhs.folder.hasSameUTF8(as: rhs.folder) &&
                lhs.path.hasSameUTF8(as: rhs.path) && lhs.environmentKeys.hasSameUTF8(as: rhs.environmentKeys) &&
                lhs.keychainLines.hasSameUTF8(as: rhs.keychainLines)
        }

        var isResolving: Bool { !hasEmbeddedNUL && command == nil }

        var text: String {
            guard !hasEmbeddedNUL else { return "Task fields must not contain NUL characters." }
            var lines = ["As \(NSUserName()), without administrator rights:"]
            if let command {
                for (index, argument) in command.argv.enumerated() { lines.append("  [\(index)] \(argument)") }
                if command.executableMissing { lines.append("  ⚠ “\(executable)” is not an executable in PATH") }
            } else {
                lines.append("  Resolving executable…")
            }
            lines.append("in   \((folder as NSString).expandingTildeInPath)")
            lines.append("PATH \(path)")
            if !environmentKeys.isEmpty {
                lines.append("+ \(environmentKeys.count) variable(s): " + environmentKeys.joined(separator: ", "))
            }
            lines += keychainLines.map { "+ " + $0 }
            return lines.joined(separator: "\n")
        }
    }

    private func updatePreview(_ task: TaskDefinition) {
        let invalid = task.hasEmbeddedNUL
        let command = previewResolver.command(for: invalid ? nil : task) { [weak self] in
            guard let self else { return }
            updatePreview(current())
        }
        let content = PreviewContent(command: command, executable: task.mode == .direct ? task.executable : "",
                                     folder: task.workingDirectory, path: task.executionPath,
                                     environmentKeys: task.environment.keys.sorted(),
                                     keychainLines: TaskKeychain.previewLines(task.keychainEnvironment), hasEmbeddedNUL: invalid)
        guard content != previewContent else { return }
        previewContent = content
        saveButton.isEnabled = !saveInFlight && !content.isResolving
        saveAndRunButton.isEnabled = saveButton.isEnabled
        let text = content.text
        if !preview.string.hasSameUTF8(as: text) { preview.string = text }
    }

    @objc func changed() {
        guard !saveInFlight else { return }
        let shell = mode.selectedSegment == 1
        executableRow.isHidden = shell
        argumentsRow.isHidden = shell
        scriptRow.isHidden = !shell
        let schedule = kind.indexOfSelectedItem
        intervalRow.isHidden = schedule != 0
        timeRow.isHidden = schedule == 0
        weekdayRow.isHidden = schedule != 2
        updateDependentControls()
        let value = current()
        updateTildeWarning(value, shell: shell)
        let lines = max(1, TaskEditorText.normalizedLines(environment.string).split(separator: "\n", omittingEmptySubsequences: false).count)
        let height = Self.environmentHeight(lines: lines)
        if environmentHeight.constant != height { environmentHeight.constant = height }
        let pathTip = "PATH used to find the executable and passed to the command:\n" + value.executionPath
            + (value.environment["PATH"] != nil ? "\n(overridden by PATH in Environment)" : "")
        if path.toolTip != pathTip { path.toolTip = pathTip }
        updatePreview(value)
        errors.stringValue = ""
    }

    /// One line by default, growing with its contents up to five lines before scrolling.
    static func environmentHeight(lines: Int) -> CGFloat { 10 + 15 * CGFloat(min(max(lines, 1), 5)) }

    static func startsWithTilde(_ argument: String) -> Bool { argument == "~" || argument.hasPrefix("~/") }

    private func updateTildeWarning(_ value: TaskDefinition, shell: Bool) {
        let literal = shell ? nil : value.arguments.first(where: Self.startsWithTilde)
        if let literal {
            let program = (value.executable as NSString).lastPathComponent
            let text = "~ is not expanded without a shell: \(program.isEmpty ? "the program" : program) gets a literal \(literal)."
            if tildeWarning.stringValue != text { tildeWarning.stringValue = text }
        }
        if tildeRow.isHidden != (literal == nil) { tildeRow.isHidden = literal == nil }
    }

    @objc func expandTildeInArguments() {
        guard !saveInFlight else { return }
        let home = NSHomeDirectory()
        let lines = TaskEditorText.normalizedLines(arguments.string).split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            if line == "~" { return home }
            if line.hasPrefix("~/") { return home + line.dropFirst() }
            return String(line)
        }
        arguments.string = lines.joined(separator: "\n")
        changed()
    }

    func controlTextDidChange(_ obj: Notification) { changed() }
    func textDidChange(_ notification: Notification) { changed() }

    @objc private func chooseExecutable() {
        guard !saveInFlight else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/opt/homebrew/bin")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        executable.stringValue = url.path
        changed()
    }

    @objc private func chooseFolder() {
        guard !saveInFlight else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.directoryURL = URL(fileURLWithPath: current().expandedWorkingDirectory)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        folder.stringValue = url.path
        changed()
    }

    @objc private func cancel() { if canDismiss { onClose?() } }

    private func setSaveInFlight(_ saving: Bool) {
        saveInFlight = saving
        let controls: [NSControl] = [
            name, mode, executable, folder, kind, every, unit, time, network, timeout, limitEnabled, retryEnabled, path, cancelButton,
            keepAwake, acOnly
        ]
        for control in controls { control.isEnabled = !saving }
        expandTilde.isEnabled = !saving
        for button in weekdays + pickerButtons { button.isEnabled = !saving }
        for field in [arguments, script, environment, keychain] { field.isEditable = !saving }
        updateDependentControls()
        view.window?.standardWindowButton(.closeButton)?.isEnabled = !saving
        saveButton.title = saving ? "Saving…" : isNew ? "Add Task" : "Save"
        saveButton.isEnabled = !saving && previewContent?.isResolving != true
        saveAndRunButton.isEnabled = saveButton.isEnabled
    }

    @objc func saveAndRun() { save(thenRun: true) }

    @objc func saveTask() { save(thenRun: false) }

    private func save(thenRun: Bool) {
        guard !saveInFlight else { return }
        if let window = view.window, !window.makeFirstResponder(nil) { return }
        let value = current()
        updatePreview(value)
        guard previewContent?.isResolving != true else { return }
        let problems = value.validationErrors(checkWorkingDirectory: false)
        guard problems.isEmpty else {
            let examples = Array(problems.prefix(3))
            let heading = problems.count > examples.count ? ["\(problems.count) problems. First \(examples.count) shown."] : []
            showError((heading + examples).joined(separator: "\n"))
            return
        }
        let original = isNew ? nil : task
        let shownArgv = thenRun ? previewContent?.command?.argv : nil
        setSaveInFlight(true)
        Task {
            do {
                try await onSave?(value, original)
                setSaveInFlight(false)
                // Run exactly what the form previewed; the controller checks it against the saved task.
                if let shownArgv { onRunAfterSave?(value, shownArgv) }
                onClose?()
            } catch TaskScheduler.EditError.commandConflict(let latest) {
                setSaveInFlight(false)
                task = latest
                loadForm()
                showError(TaskScheduler.EditError.commandConflict(latest).localizedDescription)
            } catch {
                setSaveInFlight(false)
                showError(error.localizedDescription)
            }
        }
    }
}

/// Hosts the editor in its own small window; the popover closes while it is open.
@MainActor
final class TaskEditorWindow: NSObject, NSWindowDelegate {
    private var window: NSWindow?

    func replace(with controller: TaskEditorController) -> NSWindow? {
        if let window, !windowShouldClose(window) { return nil }
        window?.close()
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable]
        window.title = controller.title ?? "Task"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.level = .floating
        controller.onClose = { [weak window] in window?.close() }
        self.window = window
        return window
    }

    func show(_ controller: TaskEditorController, beforeShowing: (() -> Void)?) {
        guard let window = replace(with: controller) else { return }
        beforeShowing?()
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        if let screen { Self.fit(window, within: screen.visibleFrame, centered: true) }
        else { window.center() }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    static func fit(_ window: NSWindow, within visibleFrame: NSRect, centered: Bool) {
        guard let controller = window.contentViewController as? TaskEditorController else { return }
        let maximum = window.contentRect(forFrameRect: visibleFrame).height
        controller.constrainHeight(to: maximum)
        let content = controller.view.fittingSize
        let oldFrame = window.frame
        let size = window.frameRect(forContentRect: NSRect(origin: .zero, size: content)).size
        let x = centered ? visibleFrame.midX - size.width / 2 : oldFrame.minX
        let y = centered ? visibleFrame.midY - size.height / 2 : oldFrame.maxY - size.height
        let origin = NSPoint(x: max(visibleFrame.minX, min(x, visibleFrame.maxX - size.width)),
                             y: max(visibleFrame.minY, min(y, visibleFrame.maxY - size.height)))
        window.setFrame(NSRect(origin: origin, size: size), display: false)
    }

    func windowDidChangeScreen(_ notification: Notification) {
        guard let window, let screen = window.screen else { return }
        Self.fit(window, within: screen.visibleFrame, centered: false)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        (sender.contentViewController as? TaskEditorController)?.canDismiss ?? true
    }

    func windowWillClose(_ notification: Notification) { window = nil }
}

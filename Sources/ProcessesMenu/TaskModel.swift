import Foundation

// Background tasks: definitions (tasks.json), runtime state (state.json) and pure schedule math.
// Nothing here touches AppKit, processes or the real clock, so every rule is testable with fake dates.

enum TaskCommandMode: String, Codable, Sendable, CaseIterable {
    /// Executable plus an argument list, no shell involved.
    case direct
    /// Explicitly chosen: `/bin/zsh -c <script>`.
    case shell
}

enum TaskSchedule: Codable, Equatable, Sendable {
    /// Fixed absolute interval measured from the task's anchor; unaffected by DST. With `alignToClock`,
    /// slots fall on local wall-clock multiples of the interval counted from midnight (see `nextClockSlot`).
    case interval(minutes: Int, alignToClock: Bool = false)
    /// Local wall-clock time every day.
    case daily(hour: Int, minute: Int)
    /// Local wall-clock time on the given weekdays (1 = Sunday … 7 = Saturday, as in Calendar).
    case weekly(weekdays: [Int], hour: Int, minute: Int)

    static let maxIntervalMinutes = 60 * 24 * 31
    static let onTheClockSuffix = " (on the clock)"
    static let alignmentProblem = "“On the clock” needs an interval that divides 24 hours evenly "
        + "(such as 5, 10, 15, 20 or 30 minutes, or 1, 2, 3, 4, 6, 8 or 12 hours)."

    /// Clock alignment needs the same set of wall times every day.
    static func canAlign(minutes: Int) -> Bool { (1...1440).contains(minutes) && 1440 % minutes == 0 }

    var isValid: Bool {
        switch self {
        case .interval(let minutes, let aligned):
            (1...Self.maxIntervalMinutes).contains(minutes) && (!aligned || Self.canAlign(minutes: minutes))
        case .daily(let hour, let minute): (0..<24).contains(hour) && (0..<60).contains(minute)
        case .weekly(let days, let hour, let minute):
            !days.isEmpty && days.allSatisfy { (1...7).contains($0) } && (0..<24).contains(hour) && (0..<60).contains(minute)
        }
    }

    /// First slot strictly after `date`. Interval slots are anchor + k·interval, k ≥ 1; aligned ones lie after the anchor.
    func nextSlot(after date: Date, anchor: Date, calendar: Calendar) -> Date? {
        guard isValid, date.isTaskTimestamp, anchor.isTaskTimestamp else { return nil }
        switch self {
        case .interval(let minutes, true):
            return Self.nextClockSlot(after: max(date, anchor), minutes: minutes, calendar: calendar).flatMap { $0.isTaskTimestamp ? $0 : nil }
        case .interval(let minutes, false):
            let step = Double(minutes) * 60
            let k = max(1, floor(date.timeIntervalSince(anchor) / step) + 1)
            let slot = anchor.addingTimeInterval(k * step)
            return slot > date && slot.isTaskTimestamp ? slot : nil
        case .daily(let hour, let minute):
            return Self.nextWallClockSlot(after: date, matching: DateComponents(hour: hour, minute: minute, second: 0), calendar: calendar)
        case .weekly(let days, let hour, let minute):
            return Set(days).compactMap {
                Self.nextWallClockSlot(after: date, matching: DateComponents(hour: hour, minute: minute, second: 0, weekday: $0),
                                       calendar: calendar)
            }.min()
        }
    }

    private static func nextWallClockSlot(after date: Date, matching components: DateComponents, calendar: Calendar) -> Date? {
        func next(after cursor: Date) -> Date? {
            calendar.nextDate(after: cursor, matching: components, matchingPolicy: .nextTime,
                              repeatedTimePolicy: .first, direction: .forward)
        }
        guard let candidate = next(after: date) else { return nil }
        // Calendar can return the second occurrence when the search starts inside
        // the repeated hour. Resolve the candidate again from before its day.
        guard calendar.isDate(candidate, inSameDayAs: date),
              let first = next(after: calendar.startOfDay(for: candidate).addingTimeInterval(-1)),
              first < candidate, calendar.isDate(first, inSameDayAs: candidate) else { return candidate }
        return first > date ? first : next(after: candidate)
    }

    /// A local day without offset changes: each wall time is the day's start plus its seconds.
    private static func isPlainDay(_ start: Date, calendar: Calendar) -> Bool {
        guard let end = calendar.date(byAdding: .day, value: 1, to: start).map(calendar.startOfDay(for:)),
              end.timeIntervalSince(start) == 86_400 else { return false }
        let zone = calendar.timeZone
        if let transition = zone.nextDaylightSavingTimeTransition(after: start.addingTimeInterval(-1)), transition < end { return false }
        return zone.secondsFromGMT(for: start) == zone.secondsFromGMT(for: end.addingTimeInterval(-1))
    }

    /// The first occurrence of the wall time `seconds` after midnight on `day`, resolved like a daily slot:
    /// a time skipped by DST moves to the next valid time, a repeated one counts once.
    private static func wallClockSlot(on day: Date, seconds: Int, calendar: Calendar) -> Date? {
        if let slot = calendar.nextDate(after: day.addingTimeInterval(-1),
                                        matching: DateComponents(hour: seconds / 3600, minute: seconds % 3600 / 60, second: 0),
                                        matchingPolicy: .nextTime, repeatedTimePolicy: .first, direction: .forward),
           calendar.isDate(slot, inSameDayAs: day) {
            return slot
        }
        // Inside a half-hour gap (Lord Howe 02:00 → 02:30) Calendar jumps to the next day: run when the gap ends.
        guard let transition = calendar.timeZone.nextDaylightSavingTimeTransition(after: day.addingTimeInterval(-1)),
              calendar.isDate(transition, inSameDayAs: day) else { return nil }
        return transition
    }

    /// Clock-aligned slots: wall times k·interval after local midnight, each resolved like a daily time.
    /// Inside a repeated hour the wall clock reads earlier than slots already passed, so on DST days
    /// the scan starts at the current wall slot and moves forward until a slot lies after `date`.
    static func nextClockSlot(after date: Date, minutes: Int, calendar: Calendar) -> Date? {
        guard canAlign(minutes: minutes) else { return nil }
        let step = minutes * 60
        var day = calendar.startOfDay(for: date)
        let parts = calendar.dateComponents([.hour, .minute, .second], from: date)
        guard let hour = parts.hour, let minute = parts.minute, let second = parts.second else { return nil }
        var wall = (hour * 3600 + minute * 60 + second) / step * step
        for _ in 0..<4 {
            if isPlainDay(day, calendar: calendar) {
                let elapsed = date.timeIntervalSince(day)
                let next = elapsed < 0 ? 0 : (Int(floor(elapsed / Double(step))) + 1) * step
                if next < 86_400 { return day.addingTimeInterval(Double(next)) }
            } else {
                while wall < 86_400 {
                    if let slot = wallClockSlot(on: day, seconds: wall, calendar: calendar), slot > date { return slot }
                    wall += step
                }
            }
            guard let following = calendar.date(byAdding: .day, value: 1, to: day).map(calendar.startOfDay(for:)),
                  following > day else { return nil }
            day = following
            wall = 0
        }
        return nil
    }

    /// The most recent slot `s` with `after < s <= now`, or nil. Several missed slots collapse into this one,
    /// which is what makes catch-up run exactly once.
    func latestSlot(after: Date, upTo now: Date, anchor: Date, calendar: Calendar) -> Date? {
        guard isValid, now > after, now.isTaskTimestamp, after.isTaskTimestamp, anchor.isTaskTimestamp else { return nil }
        switch self {
        case .interval(let minutes, true):
            let lower = max(after, anchor)
            guard now > lower else { return nil }
            let day = calendar.startOfDay(for: now)
            let step = Double(minutes * 60)
            if Self.isPlainDay(day, calendar: calendar) {
                // Midnight is a slot, so the latest one is today's.
                let slot = day.addingTimeInterval(floor(now.timeIntervalSince(day) / step) * step)
                return slot > lower ? slot : nil
            }
            // A DST day: walk forward from shortly before now, widening once for a zone that skipped a whole day.
            for window in [step + 3 * 3600, step + 50 * 3600] {
                let start = max(lower, now.addingTimeInterval(-window))
                if let latest = walk(from: start, upTo: now, anchor: anchor, calendar: calendar) { return latest }
                if start == lower { return nil }
            }
            return nil
        case .interval(let minutes, false):
            let step = Double(minutes) * 60
            let k = floor(now.timeIntervalSince(anchor) / step)
            guard k >= 1 else { return nil }
            let slot = anchor.addingTimeInterval(k * step)
            return slot > after && slot <= now ? slot : nil
        case .daily, .weekly:
            // Walk forward with the same policy as nextSlot so DST gaps and repeats resolve identically.
            // Bound the walk: anything older than ~400 days still collapses to the latest slot.
            return walk(from: max(after, now.addingTimeInterval(-400 * 86_400)), upTo: now, anchor: anchor, calendar: calendar)
        }
    }

    private func walk(from start: Date, upTo now: Date, anchor: Date, calendar: Calendar) -> Date? {
        var cursor = start
        var latest: Date?
        for _ in 0..<1_000 {
            guard let slot = nextSlot(after: cursor, anchor: anchor, calendar: calendar), slot <= now else { break }
            latest = slot
            cursor = slot
        }
        return latest.flatMap { $0 > start ? $0 : nil }
    }

    var summary: String {
        guard isValid else { return "Invalid schedule" }
        switch self {
        case .interval(let minutes, let aligned):
            let suffix = aligned ? Self.onTheClockSuffix : ""
            if minutes % 1440 == 0 { return (minutes == 1440 ? "Every day" : "Every \(minutes / 1440) days") + suffix }
            if minutes % 60 == 0 { return (minutes == 60 ? "Every hour" : "Every \(minutes / 60) h") + suffix }
            return "Every \(minutes) min" + suffix
        case .daily(let hour, let minute):
            return String(format: "Daily at %02d:%02d", hour, minute)
        case .weekly(let days, let hour, let minute):
            let names = Calendar(identifier: .gregorian).shortWeekdaySymbols
            // Monday-first order reads naturally in a schedule.
            let ordered = days.sorted { (($0 + 5) % 7) < (($1 + 5) % 7) }
            let list = ordered.count == 5 && Set(ordered) == [2, 3, 4, 5, 6] ? "Weekdays"
                : ordered.map { names[$0 - 1] }.joined(separator: ", ")
            return String(format: "%@ at %02d:%02d", list, hour, minute)
        }
    }

    // The synthesized shape ({"interval": {"minutes": 60}}); `alignToClock` is written only when set,
    // so files without it decode unchanged and unaligned schedules encode exactly as before.
    private enum CaseKeys: String, CodingKey { case interval, daily, weekly }
    private enum FieldKeys: String, CodingKey { case minutes, alignToClock, weekdays, hour, minute }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CaseKeys.self)
        guard container.allKeys.count == 1, let key = container.allKeys.first else {
            throw DecodingError.typeMismatch(TaskSchedule.self, DecodingError.Context(
                codingPath: container.codingPath, debugDescription: "Invalid number of keys found, expected one."))
        }
        let fields = try container.nestedContainer(keyedBy: FieldKeys.self, forKey: key)
        switch key {
        case .interval:
            self = .interval(minutes: try fields.decode(Int.self, forKey: .minutes),
                             alignToClock: try fields.decodeIfPresent(Bool.self, forKey: .alignToClock) ?? false)
        case .daily:
            self = .daily(hour: try fields.decode(Int.self, forKey: .hour), minute: try fields.decode(Int.self, forKey: .minute))
        case .weekly:
            self = .weekly(weekdays: try fields.decode([Int].self, forKey: .weekdays), hour: try fields.decode(Int.self, forKey: .hour),
                           minute: try fields.decode(Int.self, forKey: .minute))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CaseKeys.self)
        switch self {
        case .interval(let minutes, let aligned):
            var fields = container.nestedContainer(keyedBy: FieldKeys.self, forKey: .interval)
            try fields.encode(minutes, forKey: .minutes)
            if aligned { try fields.encode(true, forKey: .alignToClock) }
        case .daily(let hour, let minute):
            var fields = container.nestedContainer(keyedBy: FieldKeys.self, forKey: .daily)
            try fields.encode(hour, forKey: .hour)
            try fields.encode(minute, forKey: .minute)
        case .weekly(let days, let hour, let minute):
            var fields = container.nestedContainer(keyedBy: FieldKeys.self, forKey: .weekly)
            try fields.encode(days, forKey: .weekdays)
            try fields.encode(hour, forKey: .hour)
            try fields.encode(minute, forKey: .minute)
        }
    }
}

struct TaskDefinition: Codable, Equatable, Identifiable, Sendable {
    var id: String = UUID().uuidString
    var name: String
    var mode: TaskCommandMode = .direct
    /// Absolute path or a name looked up in `path`.
    var executable: String = ""
    var arguments: [String] = []
    /// Used only in `.shell` mode.
    var script: String = ""
    var workingDirectory: String
    var schedule: TaskSchedule
    var enabled: Bool = true
    var needsNetwork: Bool = false
    var timeoutMinutes: Int = 15
    /// nil: always catch up once after a miss; otherwise skip a slot that is older than this.
    var catchUpLimitHours: Int? = nil
    /// nil: no retries. Otherwise a Failed or Could not start attempt is retried (see TaskRetry.swift).
    var retry: TaskRetryPolicy? = nil
    /// nil: the default PATH below.
    var path: String? = nil
    var environment: [String: String] = [:]
    /// Persisted by config edits so a later scheduler can pick up the same schedule anchor.
    var scheduleRevision: TaskScheduleRevision? = nil
    /// Stable across edits to a task. Legacy definitions and their runtime have no creation ID.
    var creationID: UUID? = nil
    /// Holds an idle-sleep power assertion while a run's process is running.
    var keepAwake: Bool = false
    /// Scheduled and catch-up slots that fall due on battery power are recorded as Skipped; Run now still runs.
    var onlyOnACPower: Bool = false
    /// Child-only variables read from generic-password Keychain items at launch. Only the references are stored.
    var keychainEnvironment: [String: KeychainRef] = [:]

    static let defaultPath = "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    var effectivePath: String { (path?.isEmpty == false ? path : nil) ?? Self.defaultPath }
    var executionPath: String { environment["PATH"] ?? effectivePath }
    var hasEmbeddedNUL: Bool {
        [id, name, executable, script, workingDirectory, path ?? ""].contains(where: \.containsNUL) ||
            arguments.contains(where: \.containsNUL) ||
            environment.contains { $0.key.containsNUL || $0.value.containsNUL } ||
            keychainEnvironment.contains { $0.key.containsNUL || $0.value.containsNUL }
    }

    /// The exact argv that will run, resolved against PATH when possible.
    func argv(resolve: (String, String) -> String? = TaskDefinition.resolveExecutable) -> [String] {
        switch mode {
        case .shell: return ["/bin/zsh", "-c", script]
        case .direct:
            let expanded = (executable as NSString).expandingTildeInPath
            return [resolve(expanded, executionPath) ?? expanded] + arguments
        }
    }

    var expandedWorkingDirectory: String { (workingDirectory as NSString).expandingTildeInPath }

    static func resolveExecutable(_ name: String, path: String) -> String? {
        if name.contains("/") { return FileManager.default.isExecutableFile(atPath: name) ? name : nil }
        for directory in path.split(separator: ":") where !directory.isEmpty {
            let candidate = String(directory) + "/" + name
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: candidate, isDirectory: &isDirectory), !isDirectory.boolValue,
               FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    /// Problems that block saving. Secrets must not be stored in the config.
    var validationErrors: [String] { validationErrors(checkWorkingDirectory: true) }

    /// The same rules without filesystem access, applied to definitions loaded from disk.
    /// A loaded task with problems is kept and shown but never scheduled or started.
    var configurationProblems: [String] { validationErrors(checkWorkingDirectory: false) }
    var isRunnable: Bool { configurationProblems.isEmpty }

    func validationErrors(checkWorkingDirectory: Bool) -> [String] {
        guard !hasEmbeddedNUL else { return ["Task fields must not contain NUL characters."] }
        var errors: [String] = []
        if id.isEmpty { errors.append("Task id must not be empty.") }
        if name.trimmingCharacters(in: .whitespaces).isEmpty { errors.append("Enter a name.") }
        switch mode {
        case .direct where executable.trimmingCharacters(in: .whitespaces).isEmpty: errors.append("Enter an executable.")
        case .shell where script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty: errors.append("Enter a shell command.")
        default: break
        }
        let words = mode == .direct ? [executable] + arguments :
            script.split(whereSeparator: { $0.isWhitespace || ";|&()`$'\"<>".contains($0) }).map(String.init)
        let quotes = CharacterSet(charactersIn: "'\"")
        if words.contains(where: {
            let basename = ($0.trimmingCharacters(in: quotes) as NSString).lastPathComponent
            return basename == "sudo" || basename == "doas"
        }) {
            errors.append("Tasks run without administrator rights; sudo and doas are not allowed.")
        }
        var isDirectory: ObjCBool = false
        let workingFolder = expandedWorkingDirectory
        if !workingFolder.hasPrefix("/") {
            errors.append("Use an absolute path for the working folder.")
        } else if checkWorkingDirectory,
                  !FileManager.default.fileExists(atPath: workingFolder, isDirectory: &isDirectory) || !isDirectory.boolValue {
            errors.append("The working folder does not exist.")
        }
        if case .interval(let minutes, true) = schedule, (1...TaskSchedule.maxIntervalMinutes).contains(minutes),
           !TaskSchedule.canAlign(minutes: minutes) {
            errors.append(TaskSchedule.alignmentProblem)
        } else if !schedule.isValid {
            errors.append("Check the schedule.")
        }
        if !(1...24 * 60).contains(timeoutMinutes) { errors.append("Timeout must be 1–1440 minutes.") }
        if let limit = catchUpLimitHours, limit < 1 { errors.append("The catch-up limit must be at least 1 hour.") }
        if let retry, !retry.isValid { errors.append(TaskRetryPolicy.rangeProblem) }
        for (key, value) in environment.sorted(by: { $0.key < $1.key }) {
            if key.isEmpty || key.contains("=") || key.contains(where: \.isWhitespace) { errors.append("Invalid variable name: \(key)") }
            if Self.looksSecret(key, value: value) {
                errors.append("\(key) looks like a secret. Do not store passwords or tokens here; let the command read them from Keychain or a protected file.")
            }
        }
        if mode == .direct {
            for argument in arguments {
                guard let shown = Self.secretArgument(argument) else { continue }
                errors.append("The argument \(shown) passes a secret on the command line. Let the command read it from Keychain or a protected file instead.")
            }
        }
        errors += TaskKeychain.validationErrors(keychainEnvironment, environment: environment)
        return errors
    }

    private func hasSameCommandBytes(as other: Self) -> Bool {
        mode == other.mode && executable.hasSameUTF8(as: other.executable) &&
            arguments.hasSameUTF8(as: other.arguments) && script.hasSameUTF8(as: other.script)
    }

    private static func samePath(_ lhs: String?, _ rhs: String?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): true
        case (let lhs?, let rhs?): lhs.hasSameUTF8(as: rhs)
        default: false
        }
    }

    // Config reload, edit conflict detection and locked release all compare definitions.
    // Swift's String equality alone can hide changes in the bytes sent to posix_spawn.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id.hasSameUTF8(as: rhs.id) && lhs.name.hasSameUTF8(as: rhs.name) && lhs.hasSameCommandBytes(as: rhs) &&
            lhs.workingDirectory.hasSameUTF8(as: rhs.workingDirectory) && samePath(lhs.path, rhs.path) &&
            lhs.environment.hasSameUTF8(as: rhs.environment) && lhs.schedule == rhs.schedule && lhs.enabled == rhs.enabled &&
            lhs.needsNetwork == rhs.needsNetwork && lhs.timeoutMinutes == rhs.timeoutMinutes &&
            lhs.catchUpLimitHours == rhs.catchUpLimitHours && lhs.scheduleRevision == rhs.scheduleRevision && lhs.creationID == rhs.creationID &&
            lhs.hasSamePowerAndSecrets(as: rhs) &&
            lhs.retry == rhs.retry
    }

    func hasSameExecutionContext(as other: Self) -> Bool {
        expandedWorkingDirectory.hasSameUTF8(as: other.expandedWorkingDirectory) &&
            executionPath.hasSameUTF8(as: other.executionPath)
    }

    func hasSameExecutionInputs(as other: Self) -> Bool {
        hasSameCommandBytes(as: other) && hasSameExecutionContext(as: other)
    }

    /// Applies just the editable fields that differ from the editor's original snapshot.
    func applyingEditorChanges(since original: Self, to latest: Self) -> Self {
        var result = latest
        func copy<T>(_ field: WritableKeyPath<TaskDefinition, T>, equal: (T, T) -> Bool) {
            if !equal(self[keyPath: field], original[keyPath: field]) {
                result[keyPath: field] = self[keyPath: field]
            }
        }
        let sameText: (String, String) -> Bool = { $0.hasSameUTF8(as: $1) }
        copy(\.name, equal: sameText)
        copy(\.mode, equal: ==)
        copy(\.executable, equal: sameText)
        copy(\.arguments) { $0.hasSameUTF8(as: $1) }
        copy(\.script, equal: sameText)
        copy(\.workingDirectory, equal: sameText)
        copy(\.schedule, equal: ==)
        copy(\.needsNetwork, equal: ==)
        copy(\.timeoutMinutes, equal: ==)
        copy(\.catchUpLimitHours, equal: ==)
        copy(\.retry, equal: ==)
        copy(\.path, equal: Self.samePath)
        copy(\.environment) { $0.hasSameUTF8(as: $1) }
        copy(\.keepAwake, equal: ==)
        copy(\.onlyOnACPower, equal: ==)
        copy(\.keychainEnvironment) { $0.hasSameUTF8(as: $1) }
        return result
    }

    /// Name check without a value: a credentials name is treated as secret.
    static func looksSecret(_ key: String) -> Bool { looksSecret(key, value: nil) }

    /// A name looks secret when its final word is a secret word (GH_TOKEN, DB_PASSWORD, OPENAI_API_KEY,
    /// githubToken) or it contains SECRET/PASSWORD/PASSWD, unless it names a location (…_FILE, …_DIR, …_PATH).
    /// Words are split at `_`, `-`, `.` and camelCase boundaries, so TOKENIZERS_PARALLELISM and MAX_TOKENS are fine.
    /// A CREDENTIAL(S) name is accepted when its value is a path (GOOGLE_APPLICATION_CREDENTIALS=/…/key.json).
    static func looksSecret(_ key: String, value: String?) -> Bool {
        let words = secretNameWords(key)
        guard let last = words.last else { return false }
        if nonSecretEndings.contains(last) { return false }
        if words.contains(where: { strongSecretWords.contains($0) }) { return true }
        if secretEndings.contains(where: { last.hasSuffix($0) }) { return true }
        if words.count >= 2, secretPairs.contains(words[words.count - 2] + "_" + last) { return true }
        if last.hasSuffix("CREDENTIAL") || last.hasSuffix("CREDENTIALS") {
            guard let value else { return true }
            let trimmed = value.trimmingCharacters(in: .whitespaces)
            return !(trimmed.hasPrefix("/") || trimmed.hasPrefix("~/"))
        }
        return false
    }

    /// `--token=…`, `-password=…`, `--api-key=…` with a value attached. Separate `--token VALUE` pairs
    /// cannot be told apart from ordinary flags, so only the attached form is refused.
    static func secretArgument(_ argument: String) -> String? {
        guard argument.hasPrefix("-"), let equals = argument.firstIndex(of: "=") else { return nil }
        let name = argument[..<equals].drop(while: { $0 == "-" })
        let value = argument[argument.index(after: equals)...]
        guard !name.isEmpty, !value.isEmpty, looksSecret(String(name), value: String(value)) else { return nil }
        return String(argument[...equals]) + "…"
    }

    private static let nonSecretEndings: Set<String> = ["FILE", "FILES", "DIR", "DIRS", "DIRECTORY", "PATH", "PATHS", "HOME", "STORE",
                                                     "HELPER", "COMMAND", "CMD", "PROGRAM", "LENGTH", "LIMIT"]
    private static let strongSecretWords: Set<String> = ["SECRET", "SECRETS", "PASSWORD", "PASSWORDS", "PASSWD"]
    private static let secretEndings = ["TOKEN", "SECRET", "PASSWORD", "PASSWD", "PASSPHRASE", "APIKEY", "PRIVATEKEY"]
    private static let secretPairs: Set<String> = ["API_KEY", "PRIVATE_KEY", "SECRET_KEY", "ACCESS_KEY", "AUTH_KEY", "SIGNING_KEY",
                                                   "ENCRYPTION_KEY", "CLIENT_SECRET", "AUTH_TOKEN"]

    private static func secretNameWords(_ key: String) -> [String] {
        var words: [String] = []
        var current = ""
        var previousLower = false
        for character in key {
            if character == "_" || character == "-" || character == "." || character.isWhitespace {
                if !current.isEmpty { words.append(current) }
                current = ""
                previousLower = false
                continue
            }
            if character.isUppercase && previousLower, !current.isEmpty {
                words.append(current)
                current = ""
            }
            current.append(character)
            previousLower = character.isLowercase || character.isNumber
        }
        if !current.isEmpty { words.append(current) }
        return words.map { $0.uppercased() }
    }
}

extension Array where Element == String {
    func hasSameUTF8(as other: Self) -> Bool {
        count == other.count && zip(self, other).allSatisfy { $0.hasSameUTF8(as: $1) }
    }
}

extension Dictionary where Key == String, Value == String {
    func hasSameUTF8(as other: Self) -> Bool {
        count == other.count && allSatisfy { key, value in
            guard let index = other.index(forKey: key) else { return false }
            let entry = other[index]
            return key.hasSameUTF8(as: entry.key) && value.hasSameUTF8(as: entry.value)
        }
    }
}

extension String {
    func hasSameUTF8(as other: String) -> Bool { utf8.elementsEqual(other.utf8) }

    var containsNUL: Bool { utf8.contains(0) }
}

extension Date {
    var isTaskTimestamp: Bool {
        // Years 1900 through 2199, well within wall-clock timer and calendar arithmetic limits.
        (-2_208_988_800..<7_258_118_400).contains(timeIntervalSince1970)
    }
}

extension TaskDefinition {
    enum CodingKeys: String, CodingKey {
        case id, name, mode, executable, arguments, script, workingDirectory, schedule, enabled, needsNetwork
        case timeoutMinutes, catchUpLimitHours, path, environment, scheduleRevision, creationID
        case keepAwake, onlyOnACPower, keychainEnvironment
        case retry
    }

    /// Only name, workingDirectory and schedule are required; everything else has the documented default.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(name: try values.decode(String.self, forKey: .name),
                  workingDirectory: try values.decode(String.self, forKey: .workingDirectory),
                  schedule: try values.decode(TaskSchedule.self, forKey: .schedule))
        id = try values.decodeIfPresent(String.self, forKey: .id) ?? id
        mode = try values.decodeIfPresent(TaskCommandMode.self, forKey: .mode) ?? mode
        executable = try values.decodeIfPresent(String.self, forKey: .executable) ?? ""
        arguments = try values.decodeIfPresent([String].self, forKey: .arguments) ?? []
        script = try values.decodeIfPresent(String.self, forKey: .script) ?? ""
        enabled = try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        needsNetwork = try values.decodeIfPresent(Bool.self, forKey: .needsNetwork) ?? false
        timeoutMinutes = try values.decodeIfPresent(Int.self, forKey: .timeoutMinutes) ?? 15
        catchUpLimitHours = try values.decodeIfPresent(Int.self, forKey: .catchUpLimitHours)
        retry = try values.decodeIfPresent(TaskRetryPolicy.self, forKey: .retry)
        path = try values.decodeIfPresent(String.self, forKey: .path)
        environment = try values.decodeIfPresent([String: String].self, forKey: .environment) ?? [:]
        scheduleRevision = try values.decodeIfPresent(TaskScheduleRevision.self, forKey: .scheduleRevision)
        creationID = try values.decodeIfPresent(UUID.self, forKey: .creationID)
        keepAwake = try values.decodeIfPresent(Bool.self, forKey: .keepAwake) ?? false
        onlyOnACPower = try values.decodeIfPresent(Bool.self, forKey: .onlyOnACPower) ?? false
        keychainEnvironment = try values.decodeIfPresent([String: KeychainRef].self, forKey: .keychainEnvironment) ?? [:]
    }
}

struct TaskScheduleRevision: Codable, Equatable, Sendable {
    var id = UUID()
    let effectiveAt: Date
}

struct TaskConfig: Codable, Equatable, Sendable {
    var version = 1
    var tasks: [TaskDefinition] = []
}

enum RunStatus: String, Codable, Sendable {
    case succeeded, failed, timedOut, stopped, skipped, interrupted, launchFailed

    var isFailure: Bool { self == .failed || self == .timedOut || self == .launchFailed || self == .interrupted }
}

enum RunTrigger: String, Codable, Sendable {
    case scheduled, catchUp, manual, retry

    /// "scheduled", "catch-up", "manual" or "retry 1/3", as the task history shows it.
    func label(retry attempt: RetryAttempt?) -> String {
        switch self {
        case .scheduled: "scheduled"
        case .catchUp: "catch-up"
        case .manual: "manual"
        case .retry: attempt?.label ?? "retry"
        }
    }
}

struct RunRecord: Codable, Equatable, Sendable, Identifiable {
    static let maxDuration: TimeInterval = 366 * 86_400

    static func displaySeconds(_ duration: TimeInterval) -> Int? {
        guard (0...maxDuration).contains(duration) else { return nil }
        return Int(duration.rounded())
    }

    var hasValidValues: Bool {
        startedAt.isTaskTimestamp && slot?.isTaskTimestamp != false && Self.displaySeconds(duration) != nil &&
            skippedCount.map { $0 >= 1 } != false && retry?.isValid != false
    }
    var id: String
    var slot: Date?
    var trigger: RunTrigger
    var startedAt: Date
    var duration: TimeInterval
    var status: RunStatus
    var exitCode: Int32? = nil
    var signal: Int32? = nil
    /// Text after a final `STATUS:` line, or an explanation for skipped/failed launches.
    var summary: String? = nil
    var logPath: String? = nil
    /// Set only on a Skipped record for slots that passed while a run was in progress: consecutive
    /// overlap skips share one record (its `slot` and `startedAt` are the latest). nil in older state files.
    var skippedCount: Int? = nil
    /// Set on runs with the `.retry` trigger.
    var retry: RetryAttempt? = nil

    static let overlapReason = "The previous run was still in progress."

    static func overlapSummary(count: Int) -> String {
        count == 1 ? overlapReason : "Skipped \(count) slots while the previous run was in progress."
    }

    var resultLabel: String {
        switch status {
        case .succeeded: "Succeeded"
        case .failed: signal.map { "Failed: signal \($0)" } ?? "Failed: exit \(exitCode.map(String.init) ?? "?")"
        case .timedOut: "Timed out"
        case .stopped: "Stopped by you"
        case .skipped: (skippedCount ?? 1) > 1 ? "Skipped ×\(skippedCount!)" : "Skipped"
        case .interrupted: "Interrupted"
        case .launchFailed: "Could not start"
        }
    }
}

/// Written before a process exists and updated before letting it run, so an ambiguous
/// outcome after a crash never causes automatic replay.
struct CurrentRun: Codable, Equatable, Sendable {
    var runID: String
    var slot: Date?
    var trigger: RunTrigger
    var claimedAt: Date
    var startedAt: Date? = nil
    var pid: Int32? = nil
    var pidStartSeconds: UInt64? = nil
    var pidStartMicroseconds: UInt64? = nil
    var logPath: String? = nil
    /// The limit supplied to the launcher, saved with the PID before resume.
    var launchTimeoutMinutes: Int? = nil
    /// Set on claims with the `.retry` trigger.
    var retry: RetryAttempt? = nil

    var hasValidTimestamps: Bool {
        claimedAt.isTaskTimestamp && slot?.isTaskTimestamp != false && startedAt?.isTaskTimestamp != false
    }
}

extension CurrentRun {
    /// The history entry that closes this claim.
    func record(_ status: RunStatus, startedAt: Date, duration: TimeInterval = 0, exitCode: Int32? = nil, signal: Int32? = nil,
                summary: String?, logPath: String?) -> RunRecord {
        RunRecord(id: runID, slot: slot, trigger: trigger, startedAt: startedAt,
                  duration: min(RunRecord.maxDuration, max(0, duration)), status: status,
                  exitCode: exitCode, signal: signal, summary: summary, logPath: logPath, retry: retry)
    }
}

extension CurrentRun {
    private enum CodingKeys: String, CodingKey {
        case runID, slot, trigger, claimedAt, startedAt, pid, pidStartSeconds, pidStartMicroseconds, logPath, launchTimeoutMinutes, retry
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        runID = try fields.decode(String.self, forKey: .runID)
        slot = try fields.decodeIfPresent(Date.self, forKey: .slot)
        trigger = try fields.decode(RunTrigger.self, forKey: .trigger)
        claimedAt = try fields.decode(Date.self, forKey: .claimedAt)
        startedAt = try fields.decodeIfPresent(Date.self, forKey: .startedAt)
        pid = try fields.decodeIfPresent(Int32.self, forKey: .pid)
        pidStartSeconds = try fields.decodeIfPresent(UInt64.self, forKey: .pidStartSeconds)
        pidStartMicroseconds = try fields.decodeIfPresent(UInt64.self, forKey: .pidStartMicroseconds)
        logPath = try fields.decodeIfPresent(String.self, forKey: .logPath)
        // Preserve a verified PID even if this optional metadata is missing or damaged.
        if let timeout = try? fields.decode(Int.self, forKey: .launchTimeoutMinutes), (1...1440).contains(timeout) {
            launchTimeoutMinutes = timeout
        }
        retry = try? fields.decode(RetryAttempt.self, forKey: .retry)
    }
}

struct TaskRuntimeState: Codable, Equatable, Sendable {
    /// Slots at or before this date never count: set on creation, enabling and schedule changes.
    var anchor: Date
    /// The last slot that was accounted for (run, skipped or catch-up): “when it last should have fired”.
    var lastDueAt: Date? = nil
    /// When a run last actually started.
    var lastStartedAt: Date? = nil
    var current: CurrentRun? = nil
    /// Newest last, at most `historyLimit`.
    var history: [RunRecord] = []
    var scheduleRevisionID: UUID? = nil
    var creationID: UUID? = nil
    /// A retry after a failed attempt, waiting for its time. Never set while a run is claimed.
    var pendingRetry: PendingRetry? = nil

    static let historyLimit = 50

    var hasValidValues: Bool {
        anchor.isTaskTimestamp && lastDueAt?.isTaskTimestamp != false && lastStartedAt?.isTaskTimestamp != false &&
            current?.hasValidTimestamps != false && history.allSatisfy(\.hasValidValues) && pendingRetry?.isValid != false
    }

    mutating func append(_ record: RunRecord) {
        history.append(record)
        if history.count > Self.historyLimit { history.removeFirst(history.count - Self.historyLimit) }
    }

    /// Ends the current claim with the record built from it. Returns false if there was no claim.
    @discardableResult
    mutating func finishCurrent(_ record: (CurrentRun) -> RunRecord) -> Bool {
        guard let current else { return false }
        append(record(current))
        self.current = nil
        return true
    }

    /// The last attempt that actually tried to run (skips do not hide an earlier failure).
    var lastAttempt: RunRecord? { history.last { $0.status != .skipped } }

    /// Accounts for a slot that will not run. Slots passing while a run is in progress (`overlap`)
    /// extend a directly preceding overlap record instead of flushing real runs from the history.
    mutating func recordSkip(id: String, slot: Date, at date: Date, reason: String, overlap: Bool) {
        lastDueAt = slot
        if overlap, var last = history.last, last.status == .skipped, let count = last.skippedCount,
           last.summary == RunRecord.overlapSummary(count: count) {
            last.skippedCount = count + 1
            last.slot = slot
            last.startedAt = date
            last.summary = RunRecord.overlapSummary(count: count + 1)
            history[history.count - 1] = last
            return
        }
        append(RunRecord(id: id, slot: slot, trigger: .scheduled, startedAt: date, duration: 0, status: .skipped,
                         summary: overlap ? RunRecord.overlapSummary(count: 1) : reason, skippedCount: overlap ? 1 : nil))
    }

    @discardableResult
    mutating func applyScheduleRevision(of task: TaskDefinition) -> Bool {
        guard let revision = task.scheduleRevision, scheduleRevisionID != revision.id else { return false }
        anchor = revision.effectiveAt
        lastDueAt = nil
        scheduleRevisionID = revision.id
        return true
    }
}

extension TaskRuntimeState {
    init(for task: TaskDefinition, fallbackAnchor: Date, useRevisionDate: Bool = true) {
        self.init(anchor: (useRevisionDate ? task.scheduleRevision?.effectiveAt : nil) ?? fallbackAnchor,
                  scheduleRevisionID: task.scheduleRevision?.id, creationID: task.creationID)
    }
}

struct TaskStateFile: Codable, Equatable, Sendable {
    var version = 1
    var tasks: [String: TaskRuntimeState] = [:]
}

/// What the scheduler should do for one task at `now`.
enum ScheduleDecision: Equatable {
    case none
    case run(slot: Date, catchUp: Bool)
    case skip(slot: Date, reason: String)
}

enum ScheduleRules {
    /// Slots that pass while a run is still going are skipped rather than queued.
    static func decide(_ task: TaskDefinition, state: TaskRuntimeState, now: Date, calendar: Calendar) -> ScheduleDecision {
        guard task.enabled, task.isRunnable else { return .none }
        let after = max(state.anchor, state.lastDueAt ?? state.anchor)
        guard let slot = task.schedule.latestSlot(after: after, upTo: now, anchor: state.anchor, calendar: calendar) else { return .none }
        if state.current != nil { return .skip(slot: slot, reason: RunRecord.overlapReason) }
        let late = now.timeIntervalSince(slot)
        if let limit = task.catchUpLimitHours, late > Double(limit) * 3600 {
            return .skip(slot: slot, reason: "Overdue by \(ProcessEntry.durationLabel(seconds: Int(late))), more than the \(limit) h catch-up limit.")
        }
        // A slot found more than a minute late was missed (sleep, shutdown, app not running).
        return .run(slot: slot, catchUp: late > 60)
    }

    static func nextRun(_ task: TaskDefinition, state: TaskRuntimeState, now: Date, calendar: Calendar) -> Date? {
        guard task.enabled, task.isRunnable else { return nil }
        let after = max(now, state.lastDueAt ?? state.anchor, state.anchor)
        guard let slot = task.schedule.nextSlot(after: after, anchor: state.anchor, calendar: calendar),
              slot > after, slot.isTaskTimestamp else { return nil }
        return slot
    }
}

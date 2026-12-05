import Foundation

/// `--add-task` with flags instead of JSON, so an agent can add a task in one command:
///
///     ProcessesMenu --add-task --name "Daily report" --daily 12:00 --in ~/projects/reports -- gh workflow run report.yml
///
/// The flags are translated into the same JSON object `--add-task <file|->` accepts, so validation,
/// locking and saving are shared with the JSON form.
enum TaskCLIQuickAdd {
    struct Parsed {
        var object: [String: Any]
        var run = false
        var dryRun = false
    }

    /// Flag form: anything after `--add-task` that is a flag rather than a file path or `-`.
    static func isFlagForm(_ options: [String]) -> Bool {
        guard let first = options.first else { return false }
        return first.hasPrefix("--") && first.count > 2
    }

    static let weekdayNames: [String: Int] = ["sun": 1, "mon": 2, "tue": 3, "wed": 4, "thu": 5, "fri": 6, "sat": 7]

    static func parse(_ options: [String], currentDirectory: String) throws -> Parsed {
        var object: [String: Any] = [:]
        var parsed = Parsed(object: [:])
        var schedule: [String: Any]?
        var scheduleFlags: [String] = []
        var every: Int?
        var onTheClock = false
        var weekdays: [Int]?
        var at: (Int, Int)?
        var daily: (Int, Int)?
        var environment: [String: String] = [:]
        var keychain: [String: Any] = [:]
        var argv: [String]?
        var script: String?

        var index = 0
        func value(_ flag: String) throws -> String {
            index += 1
            guard index < options.count else { throw TaskCLI.Failure.usage("\(flag) needs a value. See --tasks-help.") }
            return options[index]
        }

        while index < options.count {
            let flag = options[index]
            switch flag {
            case "--":
                argv = Array(options[(index + 1)...])
                index = options.count
                continue
            case "--name": object["name"] = try value(flag)
            case "--id": object["id"] = try value(flag)
            case "--in", "--folder": object["workingDirectory"] = try value(flag)
            case "--shell": script = try value(flag)
            case "--every":
                every = try parseInterval(try value(flag))
                scheduleFlags.append(flag)
            case "--on-the-clock": onTheClock = true
            case "--daily":
                daily = try parseTime(try value(flag), flag: flag)
                scheduleFlags.append(flag)
            case "--weekly":
                weekdays = try parseWeekdays(try value(flag))
                scheduleFlags.append(flag)
            case "--at": at = try parseTime(try value(flag), flag: flag)
            case "--network": object["needsNetwork"] = true
            case "--keep-awake": object["keepAwake"] = true
            case "--ac-only": object["onlyOnACPower"] = true
            case "--disabled": object["enabled"] = false
            case "--timeout": object["timeoutMinutes"] = try integer(try value(flag), flag: flag)
            case "--catch-up-limit": object["catchUpLimitHours"] = try integer(try value(flag), flag: flag)
            case "--path": object["path"] = try value(flag)
            case "--retry": object["retry"] = try parseRetry(try value(flag))
            case "--env":
                let pair = try value(flag)
                guard let equals = pair.firstIndex(of: "="), equals != pair.startIndex else {
                    throw TaskCLI.Failure.usage("--env needs NAME=value, got \(pair).")
                }
                environment[String(pair[..<equals])] = String(pair[pair.index(after: equals)...])
            case "--keychain":
                let line = try value(flag)
                let refs = TaskKeychain.parseEditorLines(line)
                guard refs.count == 1, let (name, ref) = refs.first else {
                    throw TaskCLI.Failure.usage("--keychain needs NAME=service/account, got \(line).")
                }
                keychain[name] = ["service": ref.service, "account": ref.account]
            case "--run": parsed.run = true
            case "--dry-run": parsed.dryRun = true
            default:
                throw TaskCLI.Failure.usage("Unknown --add-task option \(flag). Put the command after --. See --tasks-help.")
            }
            index += 1
        }

        guard scheduleFlags.count == 1 else {
            throw TaskCLI.Failure.usage(scheduleFlags.isEmpty
                ? "Give a schedule: --every 15m, --daily 09:30 or --weekly mon,wed,fri --at 09:30."
                : "Give only one of --every, --daily and --weekly.")
        }
        if let every {
            var interval: [String: Any] = ["minutes": every]
            if onTheClock { interval["alignToClock"] = true }
            schedule = ["interval": interval]
        } else if onTheClock {
            throw TaskCLI.Failure.usage("--on-the-clock works only with --every.")
        }
        if let daily {
            if at != nil { throw TaskCLI.Failure.usage("Use --daily HH:MM without --at.") }
            schedule = ["daily": ["hour": daily.0, "minute": daily.1]]
        }
        if let weekdays {
            guard let at else { throw TaskCLI.Failure.usage("--weekly needs --at HH:MM.") }
            schedule = ["weekly": ["weekdays": weekdays, "hour": at.0, "minute": at.1]]
        } else if at != nil, daily == nil {
            throw TaskCLI.Failure.usage("--at goes with --weekly.")
        }
        object["schedule"] = schedule

        switch (argv, script) {
        case (let argv?, nil):
            guard let executable = argv.first, !executable.isEmpty else {
                throw TaskCLI.Failure.usage("Put the command after --, e.g. -- /usr/bin/rsync -a src/ dst/.")
            }
            object["executable"] = executable
            object["arguments"] = Array(argv.dropFirst())
        case (nil, let script?):
            object["mode"] = "shell"
            object["script"] = script
        case (nil, nil):
            throw TaskCLI.Failure.usage("Give the command after -- (no shell) or with --shell \"script\".")
        default:
            throw TaskCLI.Failure.usage("Use either a command after -- or --shell, not both.")
        }
        if object["workingDirectory"] == nil { object["workingDirectory"] = currentDirectory }
        if !environment.isEmpty { object["environment"] = environment }
        if !keychain.isEmpty { object["keychainEnvironment"] = keychain }
        guard object["name"] != nil else { throw TaskCLI.Failure.usage("--name is required.") }
        parsed.object = object
        return parsed
    }

    /// `15m`, `2h`, `1d`, or plain minutes (`90`).
    static func parseInterval(_ text: String) throws -> Int {
        let lower = text.lowercased()
        let units: [(String, Int)] = [("min", 1), ("m", 1), ("h", 60), ("d", 1440)]
        for (suffix, factor) in units where lower.hasSuffix(suffix) {
            if let number = Int(lower.dropLast(suffix.count)), number > 0 { return number * factor }
        }
        if let minutes = Int(lower), minutes > 0 { return minutes }
        throw TaskCLI.Failure.usage("--every needs an interval like 15m, 2h, 1d or 90 (minutes), got \(text).")
    }

    static func parseTime(_ text: String, flag: String) throws -> (Int, Int) {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let hour = Int(parts[0]), let minute = Int(parts[1]),
              (0..<24).contains(hour), (0..<60).contains(minute) else {
            throw TaskCLI.Failure.usage("\(flag) needs a 24-hour time like 09:30, got \(text).")
        }
        return (hour, minute)
    }

    /// `mon,wed,fri`, `weekdays`, `weekends`, or `daily`.
    static func parseWeekdays(_ text: String) throws -> [Int] {
        var days: Set<Int> = []
        for item in text.lowercased().split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            switch item {
            case "weekdays": days.formUnion(2...6)
            case "weekends": days.formUnion([1, 7])
            default:
                guard let day = weekdayNames[String(item.prefix(3))], item.count >= 3 else {
                    throw TaskCLI.Failure.usage("--weekly needs days like mon,wed,fri, weekdays or weekends, got \(text).")
                }
                days.insert(day)
            }
        }
        guard !days.isEmpty else { throw TaskCLI.Failure.usage("--weekly needs at least one day.") }
        return days.sorted()
    }

    /// `3` (5 minutes apart) or `3/10` (10 minutes apart).
    static func parseRetry(_ text: String) throws -> [String: Int] {
        let parts = text.split(separator: "/")
        guard (1...2).contains(parts.count), let count = Int(parts[0]),
              let delay = parts.count == 2 ? Int(parts[1]) : 5 else {
            throw TaskCLI.Failure.usage("--retry needs COUNT or COUNT/MINUTES, e.g. 3/5, got \(text).")
        }
        return ["count": count, "delayMinutes": delay]
    }

    private static func integer(_ text: String, flag: String) throws -> Int {
        guard let value = Int(text) else { throw TaskCLI.Failure.usage("\(flag) needs a whole number, got \(text).") }
        return value
    }
}

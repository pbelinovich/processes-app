import Foundation

// Pure schedule math under fixed time zones; no processes, no real clock.

func expect(_ condition: Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
    if !condition { fatalError("FAIL: \(message)", file: file, line: line) }
}

func calendar(_ zone: String) -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: zone)!
    return calendar
}

func date(_ text: String, _ zone: String) -> Date {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: zone)!
    formatter.dateFormat = "yyyy-MM-dd HH:mm"
    return formatter.date(from: text)!
}

func local(_ value: Date?, _ zone: String) -> String {
    guard let value else { return "nil" }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: zone)!
    formatter.dateFormat = "yyyy-MM-dd HH:mm"
    return formatter.string(from: value)
}

@main
enum TaskScheduleChecks {
    static func main() {
        let berlin = "Europe/Berlin"
        let cal = calendar(berlin)

        // Daily: next slot and a single latest slot after several missed days.
        let daily = TaskSchedule.daily(hour: 12, minute: 0)
        let anchor = date("2026-03-01 09:00", berlin)
        expect(local(daily.nextSlot(after: anchor, anchor: anchor, calendar: cal), berlin) == "2026-03-01 12:00", "daily next")
        let missed = daily.latestSlot(after: date("2026-03-01 12:00", berlin), upTo: date("2026-03-05 08:00", berlin), anchor: anchor, calendar: cal)
        expect(local(missed, berlin) == "2026-03-04 12:00", "several missed daily slots collapse to the latest one")
        expect(daily.latestSlot(after: date("2026-03-04 12:00", berlin), upTo: date("2026-03-05 08:00", berlin), anchor: anchor, calendar: cal) == nil,
               "an accounted slot is not returned again")
        expect(daily.latestSlot(after: anchor, upTo: date("2026-03-01 12:00", berlin), anchor: anchor, calendar: cal) == date("2026-03-01 12:00", berlin),
               "a slot exactly at now is due")

        // DST spring forward (Berlin, 29 Mar 2026: 02:00 → 03:00): 02:30 does not exist and runs at 03:00 once.
        let gap = TaskSchedule.daily(hour: 2, minute: 30)
        let beforeGap = date("2026-03-28 12:00", berlin)
        let gapSlot = gap.nextSlot(after: beforeGap, anchor: beforeGap, calendar: cal)!
        expect(local(gapSlot, berlin) == "2026-03-29 03:00", "nonexistent 02:30 runs at the next valid time, got \(local(gapSlot, berlin))")
        let afterGap = gap.nextSlot(after: gapSlot, anchor: beforeGap, calendar: cal)!
        expect(local(afterGap, berlin) == "2026-03-30 02:30", "normal schedule resumes after the gap")

        // DST fall back (Berlin, 25 Oct 2026: 03:00 → 02:00): 02:30 happens twice, the task runs only at the first.
        let repeatAnchor = date("2026-10-24 12:00", berlin)
        let first = gap.nextSlot(after: repeatAnchor, anchor: repeatAnchor, calendar: cal)!
        let second = gap.nextSlot(after: first, anchor: repeatAnchor, calendar: cal)!
        expect(second.timeIntervalSince(first) > 20 * 3600, "repeated 02:30 must not produce a second run an hour later")
        expect(gap.latestSlot(after: first, upTo: first.addingTimeInterval(3 * 3600), anchor: repeatAnchor, calendar: cal) == nil,
               "no second slot inside the repeated hour")

        for schedule in [gap, .weekly(weekdays: [1], hour: 2, minute: 30)] {
            let task = TaskDefinition(name: "Repeated hour", executable: "/bin/echo", workingDirectory: "/tmp", schedule: schedule)
            let state = TaskRuntimeState(anchor: repeatAnchor, lastDueAt: first)
            for offset in [15.0, 45.0, 60.0] {
                let now = first.addingTimeInterval(offset * 60)
                let expected = schedule == gap ? date("2026-10-26 02:30", berlin) : date("2026-11-01 02:30", berlin)
                expect(ScheduleRules.nextRun(task, state: state, now: now, calendar: cal) == expected,
                       "nextRun skips the second occurrence even when queried inside the DST fold")
                expect(ScheduleRules.decide(task, state: state, now: now, calendar: cal) == .none,
                       "decide agrees that the second occurrence is never due")
            }
        }

        // Interval: absolute, unaffected by DST; missed slots collapse.
        let hourly = TaskSchedule.interval(minutes: 60)
        let intervalAnchor = date("2026-03-29 00:10", berlin)
        let afterDST = hourly.nextSlot(after: date("2026-03-29 01:30", berlin), anchor: intervalAnchor, calendar: cal)!
        expect(afterDST.timeIntervalSince(date("2026-03-29 01:10", berlin)) == 3600, "interval stays 60 real minutes across DST")
        let latest = hourly.latestSlot(after: intervalAnchor, upTo: intervalAnchor.addingTimeInterval(5.5 * 3600), anchor: intervalAnchor, calendar: cal)!
        expect(latest == intervalAnchor.addingTimeInterval(5 * 3600), "interval latest slot")
        expect(hourly.latestSlot(after: intervalAnchor, upTo: intervalAnchor.addingTimeInterval(59 * 60), anchor: intervalAnchor, calendar: cal) == nil,
               "no slot before the first interval")

        // Weekly: Monday and Friday at 09:30.
        let weekly = TaskSchedule.weekly(weekdays: [2, 6], hour: 9, minute: 30)
        let wed = date("2026-12-02 10:00", berlin) // Wednesday
        expect(local(weekly.nextSlot(after: wed, anchor: wed, calendar: cal), berlin) == "2026-12-04 09:30", "weekly next is Friday")
        expect(local(weekly.nextSlot(after: date("2026-12-04 09:30", berlin), anchor: wed, calendar: cal), berlin) == "2026-12-07 09:30", "then Monday")
        expect(weekly.summary == "Mon, Fri at 09:30", "weekly summary: \(weekly.summary)")

        // Time zone change: 12:00 is local wall time in the new zone.
        let tokyo = calendar("Asia/Tokyo")
        let tz = daily.nextSlot(after: date("2026-12-01 13:00", berlin), anchor: anchor, calendar: tokyo)!
        expect(local(tz, "Asia/Tokyo") == "2026-12-02 12:00", "daily slot follows the new zone's wall clock")

        // Rules: catch-up once, catch-up limit, skip while running, disabled.
        var task = TaskDefinition(name: "t", executable: "/bin/echo", workingDirectory: "/tmp", schedule: daily)
        var state = TaskRuntimeState(anchor: anchor)
        state.lastDueAt = date("2026-03-01 12:00", berlin)
        let wake = date("2026-03-05 08:00", berlin)
        expect(ScheduleRules.decide(task, state: state, now: wake, calendar: cal) == .run(slot: date("2026-03-04 12:00", berlin), catchUp: true),
               "missed slots run once as catch-up")
        expect(ScheduleRules.nextRun(task, state: state, now: wake, calendar: cal) == date("2026-03-05 12:00", berlin), "next run after catch-up")
        task.catchUpLimitHours = 6
        if case .skip = ScheduleRules.decide(task, state: state, now: wake, calendar: cal) {} else { expect(false, "catch-up limit skips") }
        task.catchUpLimitHours = nil
        state.current = CurrentRun(runID: "r", slot: nil, trigger: .manual, claimedAt: wake)
        if case .skip = ScheduleRules.decide(task, state: state, now: wake, calendar: cal) {} else { expect(false, "no overlap while running") }
        state.current = nil
        task.enabled = false
        expect(ScheduleRules.decide(task, state: state, now: wake, calendar: cal) == .none, "disabled never runs")
        expect(ScheduleRules.nextRun(task, state: state, now: wake, calendar: cal) == nil, "disabled has no next run")
        task.enabled = true
        let onTime = date("2026-03-05 12:00", berlin).addingTimeInterval(2)
        state.lastDueAt = date("2026-03-04 12:00", berlin)
        expect(ScheduleRules.decide(task, state: state, now: onTime, calendar: cal) == .run(slot: date("2026-03-05 12:00", berlin), catchUp: false),
               "on-time run is not a catch-up")

        // Validation.
        for invalid in [TaskSchedule.interval(minutes: Int.max), .daily(hour: 24, minute: 0),
                        .weekly(weekdays: [Int.min, Int.max], hour: 9, minute: 30)] {
            expect(!invalid.isValid && invalid.summary == "Invalid schedule", "invalid schedules are safe to display")
            expect(invalid.nextSlot(after: anchor, anchor: anchor, calendar: cal) == nil, "invalid schedules have no next slot")
            expect(invalid.latestSlot(after: anchor, upTo: wake, anchor: anchor, calendar: cal) == nil, "invalid schedules have no due slot")
        }
        var secret = TaskDefinition(name: "s", executable: "/bin/echo", workingDirectory: "/tmp", schedule: daily)
        secret.environment = ["GITHUB_TOKEN": "x"]
        expect(secret.validationErrors.contains { $0.contains("secret") }, "secrets are rejected")
        // TASK-R6-2: secret words match whole name segments at the end, locations are allowed.
        for key in ["GH_TOKEN", "GITHUB_TOKEN", "API_KEY", "OPENAI_API_KEY", "DB_PASSWORD", "PASSWD", "AWS_SECRET_ACCESS_KEY",
                    "githubToken", "apiKey", "CLIENT_SECRET", "SSH_PRIVATE_KEY", "NPM_AUTH_TOKEN", "SECRET"] {
            secret.environment = [key: "x"]
            expect(secret.validationErrors.contains { $0.contains("looks like a secret") }, "\(key) is refused")
        }
        secret.environment = ["GOOGLE_APPLICATION_CREDENTIALS": "inline-json"]
        expect(!secret.validationErrors.isEmpty, "a credentials value that is not a path is refused")
        for (key, value) in ["TOKENIZERS_PARALLELISM": "false", "PASSWORD_STORE_DIR": "/Users/me/.password-store",
                             "GOOGLE_APPLICATION_CREDENTIALS": "/Users/me/key.json", "AWS_SHARED_CREDENTIALS_FILE": "~/.aws/credentials",
                             "MAX_TOKENS": "512", "TOKEN_LIMIT": "4", "SECRETS_PATH": "/tmp/s", "MODE": "fast"] {
            secret.environment = [key: value]
            expect(secret.validationErrors.isEmpty, "\(key) is not a secret: \(secret.validationErrors)")
        }
        secret.environment = [:]
        for argument in ["--token=abc", "--password=hunter2", "--api-key=sk-1", "-secret=x", "--github-token=ghp_1", "--apiKey=1"] {
            secret.arguments = ["run", argument]
            let errors = secret.validationErrors
            expect(errors.count == 1 && errors[0].contains("passes a secret") && !errors[0].contains(argument),
                   "\(argument) is refused without echoing its value: \(errors)")
        }
        for argument in ["--max-tokens=5", "--password-file=/tmp/p", "--token", "--token=", "token=abc", "--tokenizer=fast"] {
            secret.arguments = [argument]
            expect(secret.validationErrors.isEmpty, "\(argument) is allowed: \(secret.validationErrors)")
        }
        let shellToken = TaskDefinition(name: "s", mode: .shell, script: "echo --token=abc", workingDirectory: "/tmp", schedule: daily)
        expect(shellToken.validationErrors.isEmpty, "only argv mode inspects arguments")
        secret.arguments = []
        let sudo = TaskDefinition(name: "s", mode: .shell, script: "echo hi && sudo rm x", workingDirectory: "/tmp", schedule: daily)
        expect(sudo.validationErrors.contains { $0.contains("sudo") }, "sudo is rejected")
        for script in ["/usr/bin/sudo echo example", "'/usr/local/bin/doas' echo example", "\"sudo\" echo example"] {
            let definition = TaskDefinition(name: "guardrail", mode: .shell, script: script, workingDirectory: "/tmp", schedule: daily)
            expect(definition.validationErrors.contains { $0.contains("administrator") }, "absolute and quoted elevation tools are rejected")
        }
        let resolved = TaskDefinition(name: "e", executable: "echo", arguments: ["a b"], workingDirectory: "/tmp", schedule: daily).argv()
        expect(resolved.first == "/bin/echo" && resolved.last == "a b", "argv resolves PATH and keeps arguments separate: \(resolved)")
        print("PASS: schedule math (daily, weekly, interval, DST gap/repeat, time zone change, catch-up once/limit, overlap, validation)")
    }
}

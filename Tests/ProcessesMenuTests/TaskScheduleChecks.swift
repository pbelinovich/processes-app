import Foundation
import Testing
@testable import ProcessesMenu

// Pure schedule math under fixed time zones; no processes, no real clock.

private func calendar(_ zone: String) -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: zone)!
    return calendar
}

private func date(_ text: String, _ zone: String) -> Date {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: zone)!
    formatter.dateFormat = "yyyy-MM-dd HH:mm"
    return formatter.date(from: text)!
}

private func local(_ value: Date?, _ zone: String) -> String {
    guard let value else { return "nil" }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: zone)!
    formatter.dateFormat = "yyyy-MM-dd HH:mm"
    return formatter.string(from: value)
}

/// TASK-R6-13: every stored TaskDefinition field must be compared by ==, encoded under its CodingKey,
/// merged by the editor (or explicitly excluded) and NUL-checked if it holds text.
private func checkDefinitionFieldCoverage() throws {
    let base = TaskDefinition(id: "base", name: "Base", executable: "/bin/echo", arguments: ["a"], workingDirectory: "/tmp",
                              schedule: .interval(minutes: 60))
    let mutations: [String: (inout TaskDefinition) -> Void] = [
        "id": { $0.id = "other" }, "name": { $0.name = "Other" }, "mode": { $0.mode = .shell },
        "executable": { $0.executable = "/bin/cat" }, "arguments": { $0.arguments = ["b"] }, "script": { $0.script = "true" },
        "workingDirectory": { $0.workingDirectory = "/var" }, "schedule": { $0.schedule = .daily(hour: 1, minute: 2) },
        "enabled": { $0.enabled.toggle() }, "needsNetwork": { $0.needsNetwork.toggle() }, "timeoutMinutes": { $0.timeoutMinutes = 30 },
        "catchUpLimitHours": { $0.catchUpLimitHours = 5 }, "path": { $0.path = "/bin" }, "environment": { $0.environment = ["A": "b"] },
        "scheduleRevision": { $0.scheduleRevision = TaskScheduleRevision(effectiveAt: Date(timeIntervalSince1970: 1_800_000_000)) },
        "creationID": { $0.creationID = UUID() },
        "keepAwake": { $0.keepAwake.toggle() }, "onlyOnACPower": { $0.onlyOnACPower.toggle() },
        "keychainEnvironment": { $0.keychainEnvironment = ["GH_TOKEN": KeychainRef(service: "github", account: "me")] },
        "retry": { $0.retry = TaskRetryPolicy(count: 2, delayMinutes: 5) },
    ]
    let nulMutations: [String: (inout TaskDefinition) -> Void] = [
        "id": { $0.id += "\0" }, "name": { $0.name += "\0" }, "executable": { $0.executable += "\0" },
        "arguments": { $0.arguments.append("\0") }, "script": { $0.script += "\0" }, "workingDirectory": { $0.workingDirectory += "\0" },
        "path": { $0.path = "\0" }, "environment": { $0.environment = ["A": "\0"] },
        "keychainEnvironment": { $0.keychainEnvironment = ["A": KeychainRef(service: "s\0", account: "a")] },
    ]
    // Fields the editor deliberately never copies: identity, the separate enable switch and store-managed metadata.
    let notEdited: Set<String> = ["id", "enabled", "scheduleRevision", "creationID"]
    let fields = Mirror(reflecting: base).children.compactMap(\.label)
    expect(Set(fields) == Set(mutations.keys), "the field table matches TaskDefinition: \(Set(fields).symmetricDifference(mutations.keys))")
    for field in fields {
        var changed = base
        let mutate = try #require(mutations[field], "no mutation for \(field)")
        mutate(&changed)
        expect(changed != base, "== compares \(field)")
        expect(TaskDefinition.CodingKeys(stringValue: field) != nil, "\(field) has a CodingKey")
        let decoded = try TaskStore.decoder.decode(TaskDefinition.self, from: TaskStore.encoder.encode(changed))
        expect(decoded == changed, "\(field) survives encoding and decoding")
        let merged = changed.applyingEditorChanges(since: base, to: base)
        expect((merged == changed) != notEdited.contains(field), "the editor merge \(notEdited.contains(field) ? "skips" : "copies") \(field)")
        let value = try #require(Mirror(reflecting: changed).children.first { $0.label == field }).value
        let holdsText = value is String || value is String? || value is [String] || value is [String: String] ||
            value is [String: KeychainRef]
        expect(holdsText == (nulMutations[field] != nil), "\(field) has a NUL check exactly when it holds text")
        if let addNUL = nulMutations[field] {
            var withNUL = base
            addNUL(&withNUL)
            expect(withNUL.hasEmbeddedNUL, "hasEmbeddedNUL covers \(field)")
        }
    }
}

/// Deterministic so a failure reproduces; the seed is printed with any mismatch.
private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// TASK-R6-13: latestSlot(after:upTo:) agrees with walking nextSlot forward, across DST zones and random dates.
private func checkRandomSchedules() {
    let seed: UInt64 = 0x5EED_2026_1205
    var random = SplitMix64(state: seed)
    let zones = ["Europe/Berlin", "America/New_York", "Australia/Lord_Howe", "Asia/Tokyo", "America/Santiago", "UTC"]
    // Bias toward the hours DST transitions touch (00:00–03:59).
    let hours = Array(0..<24) + [0, 1, 2, 2, 2, 3]
    var cases = 0
    for index in 0..<400 {
        let zone = zones[Int.random(in: 0..<zones.count, using: &random)]
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: zone)!
        let hour = hours.randomElement(using: &random)!, minute = [0, 15, 30, 45, 59].randomElement(using: &random)!
        let schedule: TaskSchedule
        switch index % 3 {
        case 0: schedule = .daily(hour: hour, minute: minute)
        case 1:
            let days = (1...7).filter { _ in Bool.random(using: &random) }
            schedule = .weekly(weekdays: days.isEmpty ? [1] : days, hour: hour, minute: minute)
        default: schedule = .interval(minutes: [1, 7, 60, 90, 1440, 2880].randomElement(using: &random)!)
        }
        // 2025–2028, whole or fractional seconds, so walks cross spring and autumn transitions.
        let anchor = Date(timeIntervalSince1970: Double.random(in: 1_735_689_600...1_830_297_600, using: &random).rounded(.down))
        let start = anchor.addingTimeInterval(Double.random(in: 0...(10 * 86_400), using: &random))
        let end = start.addingTimeInterval(Double.random(in: 1...(40 * 86_400), using: &random))
        let limitedEnd: Date
        if case .interval(let minutes, _) = schedule, minutes < 60 { limitedEnd = min(end, start.addingTimeInterval(2 * 86_400)) }
        else { limitedEnd = end }
        var walked: Date?
        var cursor = start
        var steps = 0
        while let slot = schedule.nextSlot(after: cursor, anchor: anchor, calendar: cal), slot <= limitedEnd {
            expect(slot > cursor, "nextSlot moves forward (seed \(seed), case \(index), \(zone), \(schedule))")
            walked = slot
            cursor = slot
            steps += 1
            expect(steps < 10_000, "the walk terminates")
        }
        let latest = schedule.latestSlot(after: start, upTo: limitedEnd, anchor: anchor, calendar: cal)
        expect(latest == walked, "latestSlot agrees with nextSlot (seed \(seed), case \(index), \(zone), \(schedule), "
               + "anchor \(anchor.timeIntervalSince1970), start \(start.timeIntervalSince1970), end \(limitedEnd.timeIntervalSince1970)): "
               + "\(String(describing: latest)) vs \(String(describing: walked))")
        if let latest {
            expect(schedule.nextSlot(after: latest, anchor: anchor, calendar: cal).map { $0 > limitedEnd } != false,
                   "no slot lies between latestSlot and now (case \(index))")
        }
        cases += 1
    }
}

/// TASK-R7-7: clock-aligned intervals fall on wall-clock multiples from local midnight and follow the daily DST rules.
private func checkClockAlignedSchedules() throws {
    let berlin = "Europe/Berlin"
    let cal = calendar(berlin)
    let quarter = TaskSchedule.interval(minutes: 15, alignToClock: true)
    let anchor = date("2026-12-01 10:07", berlin)
    expect(local(quarter.nextSlot(after: anchor, anchor: anchor, calendar: cal), berlin) == "2026-12-01 10:15", "every 15 min on the clock: :15 after 10:07")
    expect(local(quarter.nextSlot(after: date("2026-12-01 23:50", berlin), anchor: anchor, calendar: cal), berlin) == "2026-12-02 00:00",
           "the last slot of a day is followed by midnight")
    let dayBefore = anchor.addingTimeInterval(-86_400)
    let twoHours = TaskSchedule.interval(minutes: 120, alignToClock: true)
    expect(local(twoHours.nextSlot(after: date("2026-12-01 01:30", berlin), anchor: dayBefore, calendar: cal), berlin)
           == "2026-12-01 02:00", "every 2 h on the clock: 00:00, 02:00 …")
    expect(local(twoHours.nextSlot(after: date("2026-12-01 02:00", berlin), anchor: dayBefore, calendar: cal), berlin)
           == "2026-12-01 04:00", "a slot exactly at the cursor is not returned again")
    expect(twoHours.nextSlot(after: dayBefore, anchor: anchor, calendar: cal) == date("2026-12-01 12:00", berlin),
           "no aligned slot at or before the anchor")
    // Spring forward (29 Mar, 02:00 → 03:00): 02:00–02:45 do not exist and collapse into one 03:00 slot.
    var walked: [String] = []
    var cursor = date("2026-03-29 01:40", berlin)
    for _ in 0..<4 {
        cursor = try #require(quarter.nextSlot(after: cursor, anchor: date("2026-03-28 00:00", berlin), calendar: cal))
        walked.append(local(cursor, berlin))
    }
    expect(walked == ["2026-03-29 01:45", "2026-03-29 03:00", "2026-03-29 03:15", "2026-03-29 03:30"], "spring-forward gap collapses: \(walked)")
    expect(quarter.latestSlot(after: date("2026-03-29 01:45", berlin), upTo: date("2026-03-29 03:10", berlin),
                              anchor: date("2026-03-28 00:00", berlin), calendar: cal) == date("2026-03-29 03:00", berlin),
           "slots in the gap are due once at 03:00")
    // Lord Howe moves 02:00 → 02:30: the skipped 02:00 slot runs when the gap ends, the same day.
    let lordHowe = "Australia/Lord_Howe"
    let hourlyHowe = TaskSchedule.interval(minutes: 60, alignToClock: true)
    let howeGap = hourlyHowe.nextSlot(after: date("2027-10-03 01:00", lordHowe), anchor: date("2027-10-01 00:00", lordHowe), calendar: calendar(lordHowe))
    expect(local(howeGap, lordHowe) == "2027-10-03 02:30", "a slot in a half-hour gap runs at its end: \(local(howeGap, lordHowe))")
    // Fall back (25 Oct, 03:00 → 02:00): the repeated 02:00–02:45 run only in the first pass.
    let foldAnchor = date("2026-10-24 00:00", berlin)
    let firstPass = date("2026-10-25 00:45", "UTC") // 02:45 CEST
    let afterFold = try #require(quarter.nextSlot(after: firstPass, anchor: foldAnchor, calendar: cal))
    expect(afterFold == date("2026-10-25 02:00", "UTC"), "after 02:45 CEST the next slot is 03:00 CET, not the repeated 02:00: \(afterFold)")
    let insideFold = date("2026-10-25 01:20", "UTC") // 02:20 CET, second pass
    expect(quarter.nextSlot(after: insideFold, anchor: foldAnchor, calendar: cal) == afterFold,
           "queried inside the repeated hour, the next slot is still 03:00")
    expect(quarter.latestSlot(after: firstPass, upTo: insideFold, anchor: foldAnchor, calendar: cal) == nil,
           "no second-pass slot is ever due")
    // Catch-up after sleep: one run for the latest aligned slot, then the normal grid.
    let task = TaskDefinition(name: "q", executable: "/bin/echo", workingDirectory: "/tmp", schedule: quarter)
    let state = TaskRuntimeState(anchor: anchor, lastDueAt: date("2026-12-01 10:15", berlin))
    let wake = date("2026-12-01 13:37", berlin)
    expect(ScheduleRules.decide(task, state: state, now: wake, calendar: cal) == .run(slot: date("2026-12-01 13:30", berlin), catchUp: true),
           "missed aligned slots run once as catch-up")
    expect(ScheduleRules.nextRun(task, state: TaskRuntimeState(anchor: anchor, lastDueAt: date("2026-12-01 13:30", berlin)), now: wake, calendar: cal)
           == date("2026-12-01 13:45", berlin), "then the next aligned slot")
    var running = state
    running.current = CurrentRun(runID: "r", slot: nil, trigger: .manual, claimedAt: wake)
    if case .skip = ScheduleRules.decide(task, state: running, now: wake, calendar: cal) {} else { Issue.record("aligned slots skip while running") }
    // Time zone change: wall-clock alignment follows the new zone (Kathmandu is UTC+5:45).
    let kathmandu = calendar("Asia/Kathmandu")
    let hourly = TaskSchedule.interval(minutes: 60, alignToClock: true)
    expect(local(hourly.nextSlot(after: anchor, anchor: anchor, calendar: kathmandu), "Asia/Kathmandu").hasSuffix(":00"),
           "aligned slots use the current zone's wall clock")
    // Validation and summaries.
    let uneven = TaskSchedule.interval(minutes: 7, alignToClock: true)
    expect(!uneven.isValid && uneven.nextSlot(after: anchor, anchor: anchor, calendar: cal) == nil, "7 min cannot be aligned to the clock")
    let unevenTask = TaskDefinition(name: "u", executable: "/bin/echo", workingDirectory: "/tmp", schedule: uneven)
    expect(unevenTask.validationErrors == [TaskSchedule.alignmentProblem], "a specific error: \(unevenTask.validationErrors)")
    for minutes in [2880, 1441, 25 * 60] {
        expect(!TaskSchedule.interval(minutes: minutes, alignToClock: true).isValid, "\(minutes) min does not divide a day")
    }
    expect(TaskSchedule.canAlign(minutes: 90) && TaskSchedule.canAlign(minutes: 1440) && !TaskSchedule.canAlign(minutes: 0), "divisors of 1440")
    expect(quarter.summary == "Every 15 min (on the clock)" && twoHours.summary == "Every 2 h (on the clock)"
           && hourly.summary == "Every hour (on the clock)" && TaskSchedule.interval(minutes: 15).summary == "Every 15 min", "aligned summaries")
}

/// TASK-R7-7: aligned latestSlot agrees with walking nextSlot, and each slot is the earliest daily slot among its wall times.
private func checkAlignedRandomSchedules() {
    let seed: UInt64 = 0xA11_6E3D_2026
    var random = SplitMix64(state: seed)
    let zones = ["Europe/Berlin", "America/New_York", "Australia/Lord_Howe", "America/Santiago", "Asia/Kathmandu", "UTC", "America/Havana"]
    let steps = [1, 5, 15, 30, 60, 90, 120, 180, 360, 720, 1440]
    var cases = 0
    for index in 0..<300 {
        let zone = zones[Int.random(in: 0..<zones.count, using: &random)]
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: zone)!
        let minutes = steps.randomElement(using: &random)!
        let schedule = TaskSchedule.interval(minutes: minutes, alignToClock: true)
        // Mostly within two days of a DST transition, so gaps and folds are crossed.
        let base = Date(timeIntervalSince1970: Double.random(in: 1_735_689_600...1_830_297_600, using: &random).rounded(.down))
        let transition = cal.timeZone.nextDaylightSavingTimeTransition(after: base) ?? base
        let near = index % 4 == 0 ? base : transition
        let anchor = near.addingTimeInterval(-Double.random(in: 0...(2 * 86_400), using: &random).rounded(.down))
        let start = anchor.addingTimeInterval(Double.random(in: 0...86_400, using: &random))
        let span = Double.random(in: 1...((minutes < 60 ? 2 : 10) * 86_400), using: &random)
        let end = start.addingTimeInterval(span)
        var walked: Date?
        var cursor = start
        var count = 0
        while let slot = schedule.nextSlot(after: cursor, anchor: anchor, calendar: cal), slot <= end {
            expect(slot > cursor && slot > anchor, "aligned nextSlot moves forward past the anchor (seed \(seed), case \(index), \(zone), \(minutes))")
            walked = slot
            cursor = slot
            count += 1
            expect(count < 5_000, "the walk terminates")
        }
        let latest = schedule.latestSlot(after: start, upTo: end, anchor: anchor, calendar: cal)
        expect(latest == walked, "aligned latestSlot agrees with nextSlot (seed \(seed), case \(index), \(zone), \(minutes) min, "
               + "anchor \(anchor.timeIntervalSince1970), start \(start.timeIntervalSince1970), end \(end.timeIntervalSince1970)): "
               + "\(String(describing: latest)) vs \(String(describing: walked))")
        // The same slot as the earliest daily schedule at any of the aligned wall times. Not in Lord Howe:
        // there Calendar moves a daily time inside the 30-minute gap to the next day, an aligned slot to the gap's end.
        if minutes >= 30, zone != "Australia/Lord_Howe" {
            let daily = stride(from: 0, to: 1440, by: minutes).compactMap {
                TaskSchedule.daily(hour: $0 / 60, minute: $0 % 60).nextSlot(after: max(start, anchor), anchor: anchor, calendar: cal)
            }.min()
            expect(schedule.nextSlot(after: start, anchor: anchor, calendar: cal) == daily,
                   "aligned slot matches the daily rules (seed \(seed), case \(index), \(zone), \(minutes) min, start \(start.timeIntervalSince1970))")
        }
        cases += 1
    }
}

/// TASK-R7-7/8: old tasks.json schedules decode unchanged; the new keys are written only when set.
private func checkScheduleEncoding() throws {
    func json(_ value: some Encodable) throws -> String { String(decoding: try TaskStore.encoder.encode(value), as: UTF8.self) }
    func decode<T: Decodable>(_ type: T.Type, _ text: String) throws -> T { try TaskStore.decoder.decode(type, from: Data(text.utf8)) }
    try expect(decode(TaskSchedule.self, #"{"interval":{"minutes":60}}"#) == .interval(minutes: 60), "a legacy interval decodes unaligned")
    try expect(decode(TaskSchedule.self, #"{"interval":{"minutes":15,"alignToClock":true}}"#) == .interval(minutes: 15, alignToClock: true),
           "alignToClock decodes")
    try expect(decode(TaskSchedule.self, #"{"daily":{"hour":9,"minute":30}}"#) == .daily(hour: 9, minute: 30)
           && decode(TaskSchedule.self, #"{"weekly":{"weekdays":[2,6],"hour":9,"minute":30}}"#) == .weekly(weekdays: [2, 6], hour: 9, minute: 30),
           "daily and weekly decode as before")
    try expect(!json(TaskSchedule.interval(minutes: 60)).contains("alignToClock") && json(TaskSchedule.interval(minutes: 60, alignToClock: true)).contains("alignToClock"),
           "alignToClock is written only when set")
    for schedule in [TaskSchedule.interval(minutes: 60), .interval(minutes: 30, alignToClock: true), .daily(hour: 1, minute: 2),
                     .weekly(weekdays: [1, 7], hour: 3, minute: 4)] {
        try expect(decode(TaskSchedule.self, json(schedule)) == schedule, "\(schedule) round-trips")
    }
    for broken in [#"{}"#, #"{"interval":{"minutes":5},"daily":{"hour":1,"minute":0}}"#, #"{"interval":{}}"#] {
        expect((try? TaskStore.decoder.decode(TaskSchedule.self, from: Data(broken.utf8))) == nil, "\(broken) is rejected")
    }
    let legacy = try decode(TaskDefinition.self, #"{"name":"Old","executable":"/bin/echo","workingDirectory":"/tmp","schedule":{"interval":{"minutes":90}}}"#)
    expect(legacy.retry == nil && legacy.schedule == .interval(minutes: 90), "a legacy task has no retry and an unaligned interval")
    try expect(!json(legacy).contains("retry"), "no retry key is written for a task without retries")
    let withRetry = try decode(TaskDefinition.self, #"{"name":"New","executable":"/bin/echo","workingDirectory":"/tmp","schedule":{"daily":{"hour":1,"minute":0}},"retry":{"count":3,"delayMinutes":5}}"#)
    expect(withRetry.retry == TaskRetryPolicy(count: 3, delayMinutes: 5) && withRetry.validationErrors.isEmpty, "retry decodes and validates")
    for (count, delay) in [(0, 5), (6, 5), (3, 0), (3, 61)] {
        var invalid = withRetry
        invalid.retry = TaskRetryPolicy(count: count, delayMinutes: delay)
        expect(invalid.validationErrors == [TaskRetryPolicy.rangeProblem], "retry \(count)×\(delay) is refused")
    }
    let legacyState = try decode(TaskRuntimeState.self, #"{"anchor":1800000000,"history":[{"id":"a","trigger":"scheduled","startedAt":1800000000,"duration":1,"status":"failed"}]}"#)
    expect(legacyState.pendingRetry == nil && legacyState.history.first?.retry == nil, "legacy runtime state has no retry fields")
}


/// Schedule math (daily, weekly, interval, DST gap/repeat, time zone change, catch-up once/limit, overlap, validation):
/// one former PASS line, split into one test per topic.
@Suite(.serialized)
struct TaskScheduleChecks {
    private let berlin = "Europe/Berlin"
    private var cal: Calendar { calendar(berlin) }
    private var daily: TaskSchedule { .daily(hour: 12, minute: 0) }
    private var anchor: Date { date("2026-03-01 09:00", berlin) }
    private var wake: Date { date("2026-03-05 08:00", berlin) }

    /// Daily: next slot and a single latest slot after several missed days.
    @Test func dailyNextAndLatestSlot() {
        expect(local(daily.nextSlot(after: anchor, anchor: anchor, calendar: cal), berlin) == "2026-03-01 12:00", "daily next")
        let missed = daily.latestSlot(after: date("2026-03-01 12:00", berlin), upTo: date("2026-03-05 08:00", berlin), anchor: anchor, calendar: cal)
        expect(local(missed, berlin) == "2026-03-04 12:00", "several missed daily slots collapse to the latest one")
        expect(daily.latestSlot(after: date("2026-03-04 12:00", berlin), upTo: date("2026-03-05 08:00", berlin), anchor: anchor, calendar: cal) == nil,
               "an accounted slot is not returned again")
        expect(daily.latestSlot(after: anchor, upTo: date("2026-03-01 12:00", berlin), anchor: anchor, calendar: cal) == date("2026-03-01 12:00", berlin),
               "a slot exactly at now is due")
    }

    /// DST spring forward runs a nonexistent time once; DST fall back runs a repeated time only at its first occurrence.
    @Test func dstGapAndRepeatedHour() throws {
        // DST spring forward (Berlin, 29 Mar 2026: 02:00 → 03:00): 02:30 does not exist and runs at 03:00 once.
        let gap = TaskSchedule.daily(hour: 2, minute: 30)
        let beforeGap = date("2026-03-28 12:00", berlin)
        let gapSlot = try #require(gap.nextSlot(after: beforeGap, anchor: beforeGap, calendar: cal))
        expect(local(gapSlot, berlin) == "2026-03-29 03:00", "nonexistent 02:30 runs at the next valid time, got \(local(gapSlot, berlin))")
        let afterGap = try #require(gap.nextSlot(after: gapSlot, anchor: beforeGap, calendar: cal))
        expect(local(afterGap, berlin) == "2026-03-30 02:30", "normal schedule resumes after the gap")

        // DST fall back (Berlin, 25 Oct 2026: 03:00 → 02:00): 02:30 happens twice, the task runs only at the first.
        let repeatAnchor = date("2026-10-24 12:00", berlin)
        let first = try #require(gap.nextSlot(after: repeatAnchor, anchor: repeatAnchor, calendar: cal))
        let second = try #require(gap.nextSlot(after: first, anchor: repeatAnchor, calendar: cal))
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
    }

    /// Interval: absolute, unaffected by DST; missed slots collapse.
    @Test func intervalIsAbsolute() throws {
        let hourly = TaskSchedule.interval(minutes: 60)
        let intervalAnchor = date("2026-03-29 00:10", berlin)
        let afterDST = try #require(hourly.nextSlot(after: date("2026-03-29 01:30", berlin), anchor: intervalAnchor, calendar: cal))
        expect(afterDST.timeIntervalSince(date("2026-03-29 01:10", berlin)) == 3600, "interval stays 60 real minutes across DST")
        let latest = try #require(hourly.latestSlot(after: intervalAnchor, upTo: intervalAnchor.addingTimeInterval(5.5 * 3600), anchor: intervalAnchor, calendar: cal))
        expect(latest == intervalAnchor.addingTimeInterval(5 * 3600), "interval latest slot")
        expect(hourly.latestSlot(after: intervalAnchor, upTo: intervalAnchor.addingTimeInterval(59 * 60), anchor: intervalAnchor, calendar: cal) == nil,
               "no slot before the first interval")
    }

    /// Weekly: Monday and Friday at 09:30.
    @Test func weeklySlotsAndSummary() {
        let weekly = TaskSchedule.weekly(weekdays: [2, 6], hour: 9, minute: 30)
        let wed = date("2026-12-02 10:00", berlin) // Wednesday
        expect(local(weekly.nextSlot(after: wed, anchor: wed, calendar: cal), berlin) == "2026-12-04 09:30", "weekly next is Friday")
        expect(local(weekly.nextSlot(after: date("2026-12-04 09:30", berlin), anchor: wed, calendar: cal), berlin) == "2026-12-07 09:30", "then Monday")
        expect(weekly.summary == "Mon, Fri at 09:30", "weekly summary: \(weekly.summary)")
    }

    /// Time zone change: 12:00 is local wall time in the new zone.
    @Test func timeZoneChangeFollowsWallClock() throws {
        let tokyo = calendar("Asia/Tokyo")
        let tz = try #require(daily.nextSlot(after: date("2026-12-01 13:00", berlin), anchor: anchor, calendar: tokyo))
        expect(local(tz, "Asia/Tokyo") == "2026-12-02 12:00", "daily slot follows the new zone's wall clock")
    }

    /// Rules: catch-up once, catch-up limit, skip while running, disabled.
    @Test func catchUpLimitOverlapAndDisabled() {
        var task = TaskDefinition(name: "t", executable: "/bin/echo", workingDirectory: "/tmp", schedule: daily)
        var state = TaskRuntimeState(anchor: anchor)
        state.lastDueAt = date("2026-03-01 12:00", berlin)
        expect(ScheduleRules.decide(task, state: state, now: wake, calendar: cal) == .run(slot: date("2026-03-04 12:00", berlin), catchUp: true),
               "missed slots run once as catch-up")
        expect(ScheduleRules.nextRun(task, state: state, now: wake, calendar: cal) == date("2026-03-05 12:00", berlin), "next run after catch-up")
        task.catchUpLimitHours = 6
        if case .skip = ScheduleRules.decide(task, state: state, now: wake, calendar: cal) {} else { Issue.record("catch-up limit skips") }
        task.catchUpLimitHours = nil
        state.current = CurrentRun(runID: "r", slot: nil, trigger: .manual, claimedAt: wake)
        if case .skip = ScheduleRules.decide(task, state: state, now: wake, calendar: cal) {} else { Issue.record("no overlap while running") }
        state.current = nil
        task.enabled = false
        expect(ScheduleRules.decide(task, state: state, now: wake, calendar: cal) == .none, "disabled never runs")
        expect(ScheduleRules.nextRun(task, state: state, now: wake, calendar: cal) == nil, "disabled has no next run")
        task.enabled = true
        let onTime = date("2026-03-05 12:00", berlin).addingTimeInterval(2)
        state.lastDueAt = date("2026-03-04 12:00", berlin)
        expect(ScheduleRules.decide(task, state: state, now: onTime, calendar: cal) == .run(slot: date("2026-03-05 12:00", berlin), catchUp: false),
               "on-time run is not a catch-up")
    }

    /// Validation: invalid schedules, secrets in environment and arguments, elevation tools, argv resolution.
    @Test func validation() {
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
    }

    /// TaskDefinition fields are covered by ==, CodingKeys, the editor merge and the NUL check.
    @Test func definitionFieldCoverage() throws { try checkDefinitionFieldCoverage() }

    /// 400 random schedules: latestSlot matches iterated nextSlot across DST zones.
    @Test func randomSchedules() { checkRandomSchedules() }

    /// Clock-aligned intervals (grid from midnight, DST gap and fold, catch-up once, overlap, zone change, validation, summaries).
    @Test func clockAlignedSchedules() throws { try checkClockAlignedSchedules() }

    /// 300 random aligned schedules: latestSlot matches iterated nextSlot and the daily DST rules.
    @Test func alignedRandomSchedules() { checkAlignedRandomSchedules() }

    /// Schedule and retry encoding is backward compatible (legacy JSON decodes unchanged, new keys only when set).
    @Test func scheduleEncoding() throws { try checkScheduleEncoding() }
}

import Foundation
import Darwin

// Keep awake, AC-only scheduling and Keychain variables with fake power and Keychain stores.
// No real power assertion is created and the user's Keychain is never read.

func expect(_ condition: Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
    if !condition { fatalError("FAIL: \(message)", file: file, line: line) }
}

final class FakePower: TaskPowerControl, @unchecked Sendable {
    private let lock = NSLock()
    private var nextID: UInt32 = 1
    private var active: [UInt32: String] = [:]
    private var created = 0
    private var battery = false
    private var batteryReads = 0

    var held: [String] { lock.withLock { active.values.sorted() } }
    var createdCount: Int { lock.withLock { created } }
    var reads: Int { lock.withLock { batteryReads } }
    var onBattery: Bool {
        get { lock.withLock { battery } }
        set { lock.withLock { battery = newValue } }
    }

    func preventIdleSleep(name: String) -> UInt32? {
        lock.withLock {
            defer { nextID += 1 }
            created += 1
            active[nextID] = name
            return nextID
        }
    }
    func allowIdleSleep(_ assertion: UInt32) {
        lock.withLock { expect(active.removeValue(forKey: assertion) != nil, "each assertion is released once") }
    }
    func isOnBatteryPower() -> Bool { lock.withLock { batteryReads += 1; return battery } }
}

struct FakeSecrets: TaskSecretStore {
    let items: [String: String]
    func read(_ ref: KeychainRef) throws -> Data {
        guard let value = items[ref.label] else { throw TaskSecretError.notFound }
        return Data(value.utf8)
    }
}

final class FakeRun: RunningTask, @unchecked Sendable {
    let pid: pid_t
    let pidStartSeconds: UInt64 = 1_000
    let pidStartMicroseconds: UInt64 = 7
    private let latch = RunOutcomeLatch()
    private let autoFinish: Bool
    init(pid: pid_t, autoFinish: Bool = false) {
        self.pid = pid
        self.autoFinish = autoFinish
    }
    func tail(_ count: Int) -> [String] { [] }
    func resume() { if autoFinish { finish(RunOutcome(status: .succeeded, exitCode: 0)) } }
    func abortBeforeResume() { latch.resolve(RunOutcome(status: .launchFailed)) }
    func stop() { latch.resolve(RunOutcome(status: .stopped, signal: SIGTERM)) }
    func finish(_ outcome: RunOutcome) { latch.resolve(outcome) }
    func waitForExit() async -> RunOutcome { await latch.wait() }
}

final class FakeLauncher: TaskLauncher, @unchecked Sendable {
    private let lock = NSLock()
    private var submitted: [LaunchRequest] = []
    private var handles: [FakeRun] = []
    private var failing = false
    private var adoptableRun: FakeRun?
    private var finishing = false
    var requests: [LaunchRequest] { lock.withLock { submitted } }
    var runs: [FakeRun] { lock.withLock { handles } }
    var failLaunch: Bool {
        get { lock.withLock { failing } }
        set { lock.withLock { failing = newValue } }
    }
    /// Runs succeed as soon as they are resumed.
    var autoFinish: Bool {
        get { lock.withLock { finishing } }
        set { lock.withLock { finishing = newValue } }
    }
    var adoptable: FakeRun? {
        get { lock.withLock { adoptableRun } }
        set { lock.withLock { adoptableRun = newValue } }
    }

    func launch(_ request: LaunchRequest) throws -> any RunningTask {
        try lock.withLock {
            if failing { throw LaunchFailure(message: "“tool” was not found in PATH.") }
            submitted.append(request)
            let run = FakeRun(pid: pid_t(41_000 + submitted.count), autoFinish: finishing)
            handles.append(run)
            return run
        }
    }
    func adopt(pid: pid_t, seconds: UInt64, microseconds: UInt64, timeout: TimeInterval, logURL: URL?, marker: String?) -> (any RunningTask)? {
        lock.withLock { adoptableRun }
    }
}

struct Online: NetworkWaiter {
    func waitForNetwork(timeout: TimeInterval) async -> Bool { true }
}

final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date
    var now: Date {
        get { lock.withLock { date } }
        set { lock.withLock { date = newValue } }
    }
    init(_ now: Date) { date = now }
}

@MainActor
func waitFor(_ message: String, timeout: Duration = .seconds(5), until condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while !condition() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    expect(condition(), message)
}

/// Every file under `directory` (state, config, logs) as text, to prove a value never reached disk.
func everythingOnDisk(_ directory: URL) -> String {
    guard let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil) else { return "" }
    return files.compactMap { ($0 as? URL).flatMap { try? Data(contentsOf: $0) }.map { String(decoding: $0, as: UTF8.self) } }
        .joined(separator: "\n")
}

@main
enum TaskPowerSecretChecks {
    @MainActor
    static func main() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("processes-power-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let work = root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        var storeIndex = 0
        func freshStore() -> TaskStore {
            storeIndex += 1
            return TaskStore(directory: root.appendingPathComponent("support-\(storeIndex)"))
        }
        func task(_ name: String, _ schedule: TaskSchedule = .interval(minutes: 60)) -> TaskDefinition {
            TaskDefinition(name: name, executable: "/bin/echo", arguments: ["hi"], workingDirectory: work.path, schedule: schedule)
        }
        func makeScheduler(_ store: TaskStore, _ launcher: FakeLauncher, _ clock: Clock, power: FakePower,
                           secrets: [String: String] = [:]) async -> TaskScheduler {
            let scheduler = TaskScheduler(store: store, launcher: launcher, network: Online(), now: { clock.now },
                                          power: power, secrets: FakeSecrets(items: secrets))
            await scheduler.start()
            return scheduler
        }
        let start = Date(timeIntervalSince1970: 1_800_000_000)

        // D1. One assertion per run while the process runs, released on exit, Stop and timeout.
        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(start), power = FakePower()
            let scheduler = await makeScheduler(store, launcher, clock, power: power)
            var job = task("Backup")
            job.keepAwake = true
            try await scheduler.add(job)
            for (index, ending) in ["exit", "stop", "timeout"].enumerated() {
                try await scheduler.runNow(job.id)
                try await waitFor("the \(ending) run is released") { scheduler.runtime(job.id)?.current?.startedAt != nil }
                expect(power.held == ["Processes: Backup"], "one named assertion while the \(ending) run runs")
                let run = launcher.runs[index]
                switch ending {
                case "exit": run.finish(RunOutcome(status: .succeeded, exitCode: 0))
                case "stop": try await scheduler.stop(job.id)
                default: run.finish(RunOutcome(status: .timedOut, signal: SIGTERM))
                }
                await scheduler.waitUntilIdle()
                expect(power.held.isEmpty, "the assertion is released after \(ending)")
            }
            expect(power.createdCount == 3, "exactly one assertion per run")
            let statuses = scheduler.runtime(job.id)?.history.map(\.status)
            expect(statuses == [.succeeded, .stopped, .timedOut], "the three runs ended as expected: \(String(describing: statuses))")

            launcher.failLaunch = true
            try await scheduler.runNow(job.id)
            await scheduler.waitUntilIdle()
            expect(scheduler.runtime(job.id)?.history.last?.status == .launchFailed && power.createdCount == 3,
                   "a launch failure never takes an assertion")
            launcher.failLaunch = false

            var plain = task("Plain")
            plain.keepAwake = false
            try await scheduler.add(plain)
            try await scheduler.runNow(plain.id)
            try await waitFor("the plain run is released") { scheduler.runtime(plain.id)?.current?.startedAt != nil }
            expect(power.createdCount == 3, "a task without keepAwake takes no assertion")
            launcher.runs.last?.finish(RunOutcome(status: .succeeded, exitCode: 0))
            await scheduler.waitUntilIdle()

            // Adopted after a restart: re-acquired while the survivor runs.
            try await scheduler.runNow(job.id)
            try await waitFor("the survivor run is released") { scheduler.runtime(job.id)?.current?.startedAt != nil }
            let survivor = FakeRun(pid: launcher.runs.last!.pid)
            let restartedLauncher = FakeLauncher(), restartedPower = FakePower()
            restartedLauncher.adoptable = survivor
            let restarted = await makeScheduler(store, restartedLauncher, clock, power: restartedPower)
            try await waitFor("the survivor is adopted") { restarted.isActive(job.id) }
            expect(restartedPower.held == ["Processes: Backup"], "an adopted keep-awake run holds a new assertion")
            restarted.releasePowerAssertions()
            expect(restartedPower.held.isEmpty, "quitting releases every assertion at once")
            survivor.finish(RunOutcome(status: .interrupted))
            await restarted.waitUntilIdle()
            expect(restartedPower.held.isEmpty && restartedPower.createdCount == 1, "completion after release is harmless")
            launcher.runs.last?.finish(RunOutcome(status: .succeeded, exitCode: 0))
            await scheduler.waitUntilIdle()
            expect(power.held.isEmpty, "the original instance released its assertion too")
        }
        print("PASS: keep awake holds one assertion per run and releases it on exit, Stop, timeout and quit; none for launch failures; adopted runs re-acquire")

        // D2. AC-only: due slots on battery are skipped (merged), manual runs still run, power is read only when due.
        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(start), power = FakePower()
            launcher.autoFinish = true
            let scheduler = await makeScheduler(store, launcher, clock, power: power)
            var job = task("Sync", .interval(minutes: 60))
            job.onlyOnACPower = true
            try await scheduler.add(job)
            let any = task("Any power", .interval(minutes: 60))
            try await scheduler.add(any)
            await scheduler.evaluate()
            expect(power.reads == 0, "no power reads while nothing is due")
            power.onBattery = true
            clock.now = start.addingTimeInterval(3_600 + 1)
            await scheduler.evaluate(); await scheduler.waitUntilIdle()
            expect(power.reads == 1, "one power read for the due AC-only slot (got \(power.reads))")
            let skipped = scheduler.runtime(job.id)?.history.last
            expect(skipped?.status == .skipped && skipped?.summary == "On battery power", "the AC-only slot is skipped on battery")
            expect(launcher.requests.map(\.taskID) == [any.id], "a task without the option still runs on battery")
            clock.now = start.addingTimeInterval(7_200 + 1)
            await scheduler.evaluate(); await scheduler.waitUntilIdle()
            let merged = scheduler.runtime(job.id)?.history.filter { $0.status == .skipped }
            expect(merged?.count == 1 && merged?.last?.resultLabel == "Skipped ×2", "consecutive battery skips share one record")
            expect(scheduler.nextRun(job.id) == start.addingTimeInterval(3 * 3_600), "the schedule continues")

            try await scheduler.runNow(job.id)
            await scheduler.waitUntilIdle()
            expect(launcher.requests.last?.notes.contains { $0.contains("on battery power") } == true, "the manual run notes battery power")

            power.onBattery = false
            clock.now = start.addingTimeInterval(3 * 3_600 + 1)
            await scheduler.evaluate(); await scheduler.waitUntilIdle()
            expect(scheduler.runtime(job.id)?.history.last?.status == .succeeded && scheduler.runtime(job.id)?.history.last?.trigger == .scheduled,
                   "on AC power the slot runs")
            expect(scheduler.failedTaskNames.isEmpty, "battery skips are not failures")
        }
        print("PASS: AC-only tasks skip due slots on battery (merged, power read only when due), run on AC, and manual runs still run with a note")

        // D3. Keychain variables reach only the child environment.
        let secretValue = "s3cr3t-\(UUID().uuidString)"
        do {
            let store = freshStore(), launcher = FakeLauncher(), clock = Clock(start), power = FakePower()
            let scheduler = await makeScheduler(store, launcher, clock, power: power, secrets: ["github/me": secretValue])
            var job = task("Release")
            job.keychainEnvironment = ["GH_TOKEN": KeychainRef(service: "github", account: "me")]
            expect(job.validationErrors.isEmpty, "a secret-looking name is allowed from Keychain: \(job.validationErrors)")
            try await scheduler.add(job)
            try await scheduler.runNow(job.id)
            try await waitFor("the run starts") { launcher.requests.count == 1 }
            let request = launcher.requests[0]
            expect(request.environment["GH_TOKEN"] == secretValue, "the value is injected into the child environment")
            expect(request.environment[LaunchRequest.markerKey] != nil, "the run marker is still set")
            expect(request.notes.contains("from Keychain: GH_TOKEN") && !request.notes.joined().contains(secretValue),
                   "the log header names the variable only")
            launcher.runs[0].finish(RunOutcome(status: .succeeded, exitCode: 0))
            await scheduler.waitUntilIdle()

            // A present and a missing item: Could not start, naming the item, with no value anywhere.
            var broken = task("Broken")
            broken.keychainEnvironment = ["A_TOKEN": KeychainRef(service: "github", account: "me"),
                                          "B_TOKEN": KeychainRef(service: "missing", account: "nobody")]
            try await scheduler.add(broken)
            try await scheduler.runNow(broken.id)
            await scheduler.waitUntilIdle()
            let failed = scheduler.runtime(broken.id)?.history.last
            expect(failed?.status == .launchFailed && failed?.resultLabel == "Could not start", "a missing item: Could not start")
            let summary = failed?.summary ?? ""
            expect(summary.contains("B_TOKEN") && summary.contains("missing") && summary.contains("nobody"),
                   "the message names the variable, service and account: \(summary)")
            expect(launcher.requests.count == 1, "nothing was launched without the item")
            let disk = everythingOnDisk(store.directory)
            expect(!disk.contains(secretValue) && !summary.contains(secretValue), "no Keychain value in state, config, history or logs")
            expect(disk.contains("\"service\"") && disk.contains("missing"), "the reference itself is stored")
        }
        print("PASS: Keychain values are injected into the child only; a missing item is Could not start naming the item, no value on disk")

        // D3. Validation, JSON, backward compatibility, run approval and editor text.
        do {
            func errors(_ refs: [String: KeychainRef], environment: [String: String] = [:]) -> [String] {
                var job = task("V")
                job.keychainEnvironment = refs
                job.environment = environment
                return job.validationErrors(checkWorkingDirectory: false)
            }
            let ref = KeychainRef(service: "github", account: "me")
            expect(errors(["GH_TOKEN": ref, "_X1": ref]).isEmpty, "valid names")
            expect(errors(["1BAD": ref]).first?.contains("Invalid Keychain variable name") == true, "a name must be env var syntax")
            expect(errors(["A-B": ref]).count == 1 && errors(["A B": ref]).count == 1 && errors(["": ref]).count == 1, "punctuation and empty names")
            expect(errors(["PATH": ref]).first?.contains("cannot come from Keychain") == true, "PATH cannot come from Keychain")
            expect(errors([LaunchRequest.markerKey: ref]).count == 1, "the run marker cannot be replaced")
            expect(errors(["MODE": ref], environment: ["MODE": "fast"]).first?.contains("both in Environment") == true,
                   "a name cannot also be in plain environment")
            expect(errors(["A": KeychainRef(service: "", account: "me")]).count == 1 && errors(["A": KeychainRef(service: "s", account: " ")]).count == 1,
                   "service and account must not be empty")
            expect(errors(["A": KeychainRef(service: "s", account: "a/b")]).count == 1, "an account must not contain /")
            expect(errors(["A": KeychainRef(service: "s\nx", account: "a")]).count == 1, "service and account are single-line")
            var withNUL = task("N")
            withNUL.keychainEnvironment = ["A": KeychainRef(service: "s", account: "a\0")]
            expect(withNUL.hasEmbeddedNUL, "NUL in a reference is refused")

            var job = task("JSON")
            job.keepAwake = true
            job.onlyOnACPower = true
            job.keychainEnvironment = ["GH_TOKEN": ref]
            let decoded = try TaskStore.decoder.decode(TaskDefinition.self, from: TaskStore.encoder.encode(job))
            expect(decoded == job, "the new fields survive a JSON round trip")
            let legacy = #"{"name":"Old","executable":"/bin/echo","workingDirectory":"/tmp","schedule":{"interval":{"minutes":5}}}"#
            let old = try TaskStore.decoder.decode(TaskConfig.self, from: Data(#"{"version":1,"tasks":[\#(legacy)]}"#.utf8)).tasks[0]
            expect(!old.keepAwake && !old.onlyOnACPower && old.keychainEnvironment.isEmpty, "old tasks.json decodes with defaults")
            let cli = #"{"name":"CLI","executable":"/bin/echo","workingDirectory":"/tmp","schedule":{"interval":{"minutes":5}},"keepAwake":true,"onlyOnACPower":true,"keychainEnvironment":{"GH_TOKEN":{"service":"github","account":"me"}}}"#
            let fromCLI = try TaskCLI.decode(Data(cli.utf8), existing: nil)
            expect(fromCLI.keepAwake && fromCLI.onlyOnACPower && fromCLI.keychainEnvironment == ["GH_TOKEN": ref], "the documented --add-task JSON decodes")
            let update = try TaskCLI.decode(Data(#"{"id":"\#(fromCLI.id)","keychainEnvironment":{}}"#.utf8), existing: [fromCLI])
            expect(update.keychainEnvironment.isEmpty && update.keepAwake, "--update-task replaces only the given field")

            let preview = TaskRunPreview(task: job, argv: job.argv())
            var changedRef = job
            changedRef.keychainEnvironment = ["GH_TOKEN": KeychainRef(service: "github", account: "other")]
            expect(preview.matchesExecutionInputs(of: job) && !preview.matchesExecutionInputs(of: changedRef),
                   "Run now approval compares Keychain references")
            var composed = job
            composed.keychainEnvironment = ["GH_TOKEN": KeychainRef(service: "caf\u{E9}", account: "me")]
            var decomposed = job
            decomposed.keychainEnvironment = ["GH_TOKEN": KeychainRef(service: "cafe\u{301}", account: "me")]
            expect(composed != decomposed, "references are compared by UTF-8 bytes")

            let parsed = TaskKeychain.parseEditorLines("GH_TOKEN=github/me\r\n\n  NPM_TOKEN = registry.npmjs.org/ci/bot \nBAD=nosplash\nEMPTY")
            expect(parsed == ["GH_TOKEN": ref, "NPM_TOKEN": KeychainRef(service: "registry.npmjs.org/ci", account: "bot"),
                              "BAD": KeychainRef(service: "nosplash", account: ""), "EMPTY": KeychainRef(service: "", account: "")],
                   "editor lines parse NAME=service/account at the last /: \(parsed)")
            var parsedTask = task("P")
            parsedTask.keychainEnvironment = parsed
            expect(parsedTask.validationErrors(checkWorkingDirectory: false).count == 2, "lines without service/account are reported")
            let text = TaskKeychain.editorText(["NPM_TOKEN": KeychainRef(service: "registry.npmjs.org/ci", account: "bot"), "GH_TOKEN": ref])
            expect(text == "GH_TOKEN=github/me\nNPM_TOKEN=registry.npmjs.org/ci/bot", "editor text is sorted lines")
            expect(TaskKeychain.parseEditorLines(text).count == 2 && TaskKeychain.parseEditorLines(text)["NPM_TOKEN"]?.account == "bot",
                   "editor text parses back")
            expect(TaskKeychain.previewLines(["GH_TOKEN": ref]) == ["GH_TOKEN=‹Keychain: github/me›"], "the preview shows the reference")
            let environment = LaunchRequest.environment(for: job, runID: "r", secrets: ["GH_TOKEN": "v"], base: [:])
            expect(environment["GH_TOKEN"] == "v" && environment[LaunchRequest.markerKey] == "\(job.id)/r", "secrets merge before the marker")
        }
        print("PASS: Keychain references validate names and items, round-trip through JSON and the editor, decode old files, and gate Run now")
    }
}

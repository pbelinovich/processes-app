import Foundation
import Darwin
import Testing
@testable import ProcessesMenu

// Real runs of harmless commands (echo, sleep, false, sh loops, the compiled fixture) in a private temporary folder.

private func mode(_ path: String) -> Int {
    var info = stat()
    return stat(path, &info) == 0 ? Int(info.st_mode & 0o777) : -1
}

/// Points fd 1 and 2 at a pipe (RLIMIT_FSIZE does not apply to pipes) until `restore`, which copies
/// what was written to the original destinations. Keeps a file size limit away from redirected test output.
private final class StandardOutputDetour: @unchecked Sendable {
    private let saved: (out: Int32, err: Int32)
    private let readEnd: Int32
    private let drained = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var captured = Data()
    private var restored = false

    init() throws {
        fflush(nil)
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { throw POSIXError(.EIO) }
        _ = fcntl(fds[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(fds[1], F_SETFD, FD_CLOEXEC)
        saved = (dup(STDOUT_FILENO), dup(STDERR_FILENO))
        readEnd = fds[0]
        dup2(fds[1], STDOUT_FILENO)
        dup2(fds[1], STDERR_FILENO)
        close(fds[1])
        Thread.detachNewThread { [self] in
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = read(readEnd, &buffer, buffer.count)
                if count > 0 { lock.withLock { captured.append(contentsOf: buffer[..<count]) } }
                else if count == 0 || errno != EINTR { break }
            }
            drained.signal()
        }
    }

    func restore() {
        guard !restored else { return }
        restored = true
        fflush(nil)
        dup2(saved.out, STDOUT_FILENO)
        dup2(saved.err, STDERR_FILENO)
        close(saved.out)
        close(saved.err)
        _ = drained.wait(timeout: .now() + 5)
        close(readEnd)
        let output = lock.withLock { captured }
        output.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let written = write(STDOUT_FILENO, bytes.baseAddress! + offset, bytes.count - offset)
                if written <= 0 { break }
                offset += written
            }
        }
    }
}

private func alive(_ pid: pid_t) -> Bool {
    guard let info = ProcessService.details(pid) else { return false }
    return info.pbi_status != UInt32(SZOMB)
}

/// Starts only the fixture executable, without the task marker. With a group argument,
/// the test owns the child directly and can reap it after verifying that Stop left it alone.
private func spawnUnmarkedHold(group: pid_t? = nil, detached: Bool = false) throws -> pid_t {
    var attributes: posix_spawnattr_t?
    let initError = posix_spawnattr_init(&attributes)
    guard initError == 0 else { throw POSIXError(.init(rawValue: initError) ?? .EIO) }
    defer { posix_spawnattr_destroy(&attributes) }
    if let group {
        let groupError = posix_spawnattr_setpgroup(&attributes, group)
        let flagError = posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP))
        guard groupError == 0 && flagError == 0 else { throw POSIXError(.EINVAL) }
    } else if detached {
        guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID)) == 0 else { throw POSIXError(.EINVAL) }
    }
    let executable = try ProcessFixture.path()
    let args = [strdup(executable), strdup(detached ? "--hold-detached" : "--hold-for-adoption"), nil]
    defer { args.forEach { free($0) } }
    var child: pid_t = 0
    let result = posix_spawn(&child, executable, nil, &attributes, args, [nil])
    guard result == 0 else { throw POSIXError(.init(rawValue: result) ?? .EIO) }
    return child
}

private func waitForFixture(_ condition: () -> Bool) async throws {
    for _ in 0..<200 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw LaunchFailure(message: "Fixture did not reach the expected state.")
}

private func readPID(_ url: URL, sourceLocation: SourceLocation = #_sourceLocation) throws -> pid_t {
    let text = try String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    return try #require(pid_t(text), "PID file \(url.lastPathComponent) holds a PID", sourceLocation: sourceLocation)
}

/// One private support folder, working folder and launcher per test.
private final class RunnerHarness {
    let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("processes-runner-\(UUID().uuidString)")
    let store: TaskStore
    let work: URL
    let launcher = LiveTaskLauncher(stopGrace: 1)
    private var counter = 0

    init() throws {
        store = TaskStore(directory: root.appendingPathComponent("Support"))
        work = root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func request(_ argv: [String], timeout: TimeInterval = 30, limit: Int = 5 * 1_048_576,
                 task: TaskDefinition? = nil) -> LaunchRequest {
        counter += 1
        let definition = task ?? TaskDefinition(name: "check", executable: argv[0], workingDirectory: work.path, schedule: .interval(minutes: 60))
        let runID = "run\(counter)"
        var request = LaunchRequest(taskID: definition.id, runID: runID, name: definition.name, argv: argv, workingDirectory: work.path,
                                    environment: LaunchRequest.environment(for: definition, runID: runID,
                                                                           base: ["HOME": NSHomeDirectory(), "CLAUDE_CODE_SESSION_ID": "agent-session",
                                                                                  "CODEX_THREAD_ID": "thread", "PATH": "/usr/bin"]),
                                    timeout: timeout, logURL: store.logDirectory(definition.id).appendingPathComponent("\(counter)-\(runID).log"))
        request.maxLogBytes = limit
        return request
    }

    func start(_ request: LaunchRequest) throws -> any RunningTask {
        let run = try launcher.launch(request)
        run.resume()
        return run
    }

    func log(_ request: LaunchRequest) -> String { (try? String(contentsOf: request.logURL, encoding: .utf8)) ?? "" }
}

// The task runner (argv without shell, folder, timestamps, stderr, STATUS, env, 5 MB cap, timeout, hung group,
// stop, detached child, launch failure, adoption, log retention, permissions) is covered by the tests below.
@Suite(.serialized)
struct TaskRunnerChecks {
    /// Task runner: success, argv without shell, working folder, timestamps, stderr, STATUS, log permissions
    @Test func successFolderTimestampsStatusAndPermissions() async throws {
        let h = try RunnerHarness()
        // Success, separate argv (no shell), timestamps, stdout/stderr tagged, working folder, STATUS line.
        let ok = h.request(["/bin/sh", "-c", "pwd; echo to-stderr >&2; echo 'STATUS: 3 files synced' >&2", "ignored-arg"])
        let outcome = await (try h.start(ok)).waitForExit()
        expect(outcome.status == .succeeded && outcome.exitCode == 0, "exit 0 succeeds: \(outcome)")
        expect(outcome.summary == "3 files synced", "final STATUS: line becomes the summary: \(String(describing: outcome.summary))")
        let okLog = h.log(ok)
        expect(okLog.contains(" out /private\(h.work.path)") || okLog.contains(" out \(h.work.path)"), "runs in the working folder:\n\(okLog)")
        expect(okLog.contains(" err to-stderr"), "stderr is captured with a marker")
        expect(okLog.range(of: #"\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d{3} out"#, options: .regularExpression) != nil, "lines carry timestamps")
        if okLog.contains("waitid failed") { print("NOTE: waitid is unavailable in this environment; exit detection falls back to polling") }
        expect(mode(ok.logURL.path) == 0o600 && mode(ok.logURL.deletingLastPathComponent().path) == 0o700, "log 0600, folder 0700")
        let header = okLog.split(separator: "\n").filter { $0.hasPrefix("#") }.joined(separator: "\n")
        expect(!header.contains("HOME=") && !header.contains("PATH="), "the header never prints environment values")
        let streamLog = try TaskLogWriter(url: h.request(["/bin/echo"]).logURL, limit: 8192)
        // TASK-R6-6: stdout's last STATUS line wins regardless of how the two pipes interleave.
        streamLog.line("STATUS: early stderr", stream: "err")
        expect(streamLog.statusLine == "early stderr", "without a stdout STATUS, stderr's STATUS is the fallback")
        streamLog.line("STATUS: earlier stdout", stream: "out")
        streamLog.line("STATUS: newer stdout", stream: "out")
        streamLog.line("ordinary later stdout", stream: "out")
        streamLog.line("STATUS: latest stderr", stream: "err")
        streamLog.line("ordinary later stderr", stream: "err")
        expect(streamLog.statusLine == "newer stdout", "the last stdout STATUS line wins over stderr and later output")
        streamLog.line("STATUS:   ", stream: "out")
        expect(streamLog.statusLine == "newer stdout", "an empty STATUS line does not clear the summary")
        streamLog.close()
    }

    /// Task runner: the exit time is taken when the child exits, not when the suspended spawn is reported
    @Test func durationCountsFromResumeToExit() async throws {
        let h = try RunnerHarness()
        let sleeper = h.request(["/bin/sleep", "1"])
        let run = try h.launcher.launch(sleeper)
        // Give the exit waiter time to observe the suspended child before it resumes.
        try await Task.sleep(nanoseconds: 300_000_000)
        let resumed = Date()
        run.resume()
        let outcome = await run.waitForExit()
        let measured = outcome.endedAt.map { $0.timeIntervalSince(resumed) } ?? -1
        expect(outcome.status == .succeeded && measured >= 0.9 && measured < 5,
               "a 1 s child ends about 1 s after resume, not before it ran (measured \(measured) s)")
        let footer = h.log(sleeper).split(separator: "\n").last.map(String.init) ?? ""
        expect(!footer.contains("after 0.0 s") && footer.contains("succeeded"), "the log footer reports the real duration: \(footer)")
    }

    /// Task runner: non-zero exit, arguments are not interpreted by a shell, embedded NUL is rejected
    @Test func failureArgumentsAndEmbeddedNUL() async throws {
        let h = try RunnerHarness()
        // Non-zero exit, argument with spaces stays one argument.
        let fail = h.request(["/usr/bin/false"])
        let outcome = await (try h.start(fail)).waitForExit()
        expect(outcome.status == .failed && outcome.exitCode == 1, "false fails with exit 1: \(outcome)")
        let spaced = h.request(["/bin/echo", "a  b", "$HOME"])
        _ = await (try h.start(spaced)).waitForExit()
        expect(h.log(spaced).contains(" out a  b $HOME"), "arguments are not interpreted by a shell")
        do {
            _ = try h.start(h.request(["/bin/echo", "left\0right"]))
            expect(false, "runner must reject a command with an embedded NUL")
        } catch {
            expect(error.localizedDescription.contains("NUL"), "the runner reports the NUL instead of truncating the argument")
        }
    }

    /// Task runner: default PATH, no inherited agent markers, the run marker, no environment values in the header
    @Test func environment() async throws {
        let h = try RunnerHarness()
        // Environment: default PATH, no inherited agent markers, values never logged.
        let env = h.request(["/usr/bin/env"])
        _ = await (try h.start(env)).waitForExit()
        let envLog = h.log(env)
        expect(envLog.contains("PATH=/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin"), "default PATH includes Homebrew")
        expect(!envLog.contains("CLAUDE_CODE_SESSION_ID") && !envLog.contains("CODEX_THREAD_ID"), "agent markers are not inherited")
        expect(envLog.contains("PROCESSES_TASK_RUN="), "runs carry their own marker")
        let header = envLog.split(separator: "\n").filter { $0.hasPrefix("#") }.joined(separator: "\n")
        expect(!header.contains("HOME=") && !header.contains("PATH="), "the header never prints environment values")
    }

    /// Task runner: output above the cap keeps the file bounded with notes and STATUS; long headers leave room
    @Test func outputCapAndLongHeaders() async throws {
        let h = try RunnerHarness()
        // Output above the limit: the file stays bounded, the process is not blocked.
        let flood = h.request(["/bin/sh", "-c", "i=0; while [ $i -lt 20000 ]; do echo line-$i-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx; i=$((i+1)); done; echo 'STATUS: done'"], limit: 64 * 1024)
        var outcome = await (try h.start(flood)).waitForExit()
        let size = (try FileManager.default.attributesOfItem(atPath: flood.logURL.path)[.size] as? Int) ?? 0
        expect(outcome.status == .succeeded && size <= 64 * 1024, "log file never exceeds the limit (\(size) bytes)")
        expect(h.log(flood).contains("output exceeded") && h.log(flood).contains("succeeded, exit 0"),
               "the capped file retains both the truncation and outcome notes")
        expect(outcome.summary == "done", "STATUS still read after truncation")
        let oversizedName = TaskDefinition(name: String(repeating: "é", count: 200_000), executable: "/bin/echo",
                                           workingDirectory: h.work.path, schedule: .interval(minutes: 60))
        let cappedHeader = h.request(["/bin/echo", "captured"], limit: 8192, task: oversizedName)
        outcome = await (try h.start(cappedHeader)).waitForExit()
        let headerSize = try Data(contentsOf: cappedHeader.logURL).count
        let cappedText = h.log(cappedHeader)
        expect(outcome.status == .succeeded && headerSize <= 8192 && cappedText.contains("…")
               && cappedText.contains("captured") && cappedText.contains("succeeded, exit 0"), "long headers leave room for output and the footer")
    }

    /// Task runner: a log write failure keeps the exit status, summary and tail; the failed sink stays disabled.
    /// RLIMIT_FSIZE is process-wide: this must not overlap other tests that write files (see scripts/test.sh).
    @Test func logWriteFailureUnderFileSizeLimit() async throws {
        let h = try RunnerHarness()
        var original = rlimit()
        expect(getrlimit(RLIMIT_FSIZE, &original) == 0, "read the test process file size limit")
        // stdout/stderr may be a file already past the limit (`./scripts/test.sh > file`): while the limit is
        // set, the test process writes its own output into a pipe and copies it out once the limit is gone.
        let detour = try StandardOutputDetour()
        let handler = signal(SIGXFSZ, SIG_IGN)
        defer {
            _ = setrlimit(RLIMIT_FSIZE, &original)
            _ = signal(SIGXFSZ, handler)
            detour.restore()
        }
        var limited = original
        limited.rlim_cur = 1024
        expect(setrlimit(RLIMIT_FSIZE, &limited) == 0, "impose a file size limit")
        let note = "logWriteFailureUnderFileSizeLimit: test output kept writable under a 1 KiB file size limit\n"
        expect(note.withCString { write(STDOUT_FILENO, $0, strlen($0)) } == note.utf8.count,
               "test output stays writable while the limit is set, even when redirected to a large file")
        let limitedRun = try h.start(h.request(["/bin/sh", "-c",
            "i=0; while [ $i -lt 200 ]; do echo 'output for log failure testing'; i=$((i+1)); done; echo 'STATUS: complete'"]))
        let outcome = await limitedRun.waitForExit()
        expect(outcome.status == .succeeded && outcome.summary?.contains("Could not write the run log") == true
               && outcome.summary?.contains("complete") == true && limitedRun.tail(1) == ["STATUS: complete"],
               "report a write failure without losing the exit status, summary or tail")

        let writerRequest = h.request(["/bin/echo"])
        let writer = try TaskLogWriter(url: writerRequest.logURL, limit: 8192)
        writer.line(String(repeating: "x", count: 2048), stream: "out")
        expect(writer.summary(addingFailureTo: nil) != nil, "record the file limit failure")
        expect(setrlimit(RLIMIT_FSIZE, &original) == 0, "restore the file size limit")
        writer.line("later output", stream: "out")
        writer.close()
        expect(writer.tail(1) == ["later output"] && !h.log(writerRequest).contains("later output"),
               "the failed sink stays disabled while the in-memory tail grows")
    }

    /// run timeouts use wall-clock deadlines that elapse during sleep
    @Test func wallClockTimeouts() {
        // TASK-R6-5: timeouts are wall-clock deadlines (they elapse during sleep) for live and adopted runs.
        let target = Date().addingTimeInterval(0.3)
        let fired = DispatchSemaphore(value: 0)
        TaskTimeout.schedule(at: target) { fired.signal() }
        expect(fired.wait(timeout: .now() + 0.15) == .timedOut, "a wall-clock timeout does not fire early")
        expect(fired.wait(timeout: .now() + 2) == .success && Date() >= target.addingTimeInterval(-0.01), "it fires at its wall time")
        // A deadline that passed while the Mac slept fires at once on wake.
        TaskTimeout.schedule(at: Date().addingTimeInterval(-600)) { fired.signal() }
        expect(fired.wait(timeout: .now() + 1) == .success, "an overdue wall-clock deadline fires immediately")
        let reference = Date(timeIntervalSince1970: 1_800_000_000.25)
        let fromWall = DispatchWallTime(timespec: timespec(tv_sec: 1_800_000_000, tv_nsec: 250_000_000))
        expect(TaskTimeout.wallDeadline(reference) == fromWall, "Date converts to the same wall time")
    }

    /// Task runner: timeout stops the run; a hung group ignoring SIGTERM is force-stopped after the grace period
    @Test func timeoutAndHungGroup() async throws {
        let h = try RunnerHarness()
        let started = Date()
        let slow = h.request(["/bin/sleep", "30"], timeout: 0.5)
        var outcome = await (try h.start(slow)).waitForExit()
        expect(outcome.status == .timedOut && Date().timeIntervalSince(started) < 5, "timeout stops the run: \(outcome)")

        // Hung command with children that ignore SIGTERM: whole group is force-stopped after the grace period.
        let hung = h.request(["/bin/sh", "-c", "trap '' TERM; /bin/sleep 60 & /bin/sleep 60 & echo $! > child.pid; wait"], timeout: 0.5)
        let hungRun = try h.start(hung)
        try await Task.sleep(nanoseconds: 300_000_000)
        let childPID = try readPID(h.work.appendingPathComponent("child.pid"))
        expect(alive(childPID), "child is running before the timeout")
        let hungStart = Date()
        outcome = await hungRun.waitForExit()
        try await Task.sleep(nanoseconds: 1_600_000_000)
        expect(outcome.status == .timedOut, "hung run times out")
        expect(!alive(childPID) && !alive(hungRun.pid), "children ignoring SIGTERM are force-stopped")
        expect(Date().timeIntervalSince(hungStart) < 6, "force stop follows the grace period")
    }

    /// Task runner: a child forked by a TERM handler after the stop snapshot is killed in the original group
    @Test func childForkedDuringTerm() async throws {
        let h = try RunnerHarness()
        // A TERM handler can fork after the stop snapshot and let its leader exit.
        let lateChild = h.request(["/bin/sh", "-c", """
            trap 'trap "" TERM; /bin/sleep 8 >/dev/null 2>&1 & echo $! > late-child.pid; exit 0' TERM
            echo ready > stop-ready
            while :; do /bin/sleep 0.05; done
            """])
        let lateRun = try h.start(lateChild)
        let ready = h.work.appendingPathComponent("stop-ready")
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: ready.path) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        expect(FileManager.default.fileExists(atPath: ready.path), "TERM handler is installed")
        lateRun.stop()
        let outcome = await lateRun.waitForExit()
        let latePID = try readPID(h.work.appendingPathComponent("late-child.pid"))
        for _ in 0..<30 where alive(latePID) { try await Task.sleep(nanoseconds: 10_000_000) }
        expect(outcome.status == .stopped && !alive(latePID), "a child forked during TERM is killed in the original group")
    }

    /// Task runner: user stop; a detached child holding stdout neither keeps the run open nor is touched afterwards;
    /// continuous descendant output is bounded
    @Test func stopAndDetachedChild() async throws {
        let h = try RunnerHarness()
        // Stop by the user; a background child still holding the pipes does not keep the run open.
        let stoppable = h.request(["/bin/sh", "-c", "/bin/sleep 60 & /bin/sleep 60"])
        let stopRun = try h.start(stoppable)
        try await Task.sleep(nanoseconds: 200_000_000)
        stopRun.stop()
        var outcome = await stopRun.waitForExit()
        expect(outcome.status == .stopped, "stop by user: \(outcome)")
        let detached = h.request(["/bin/sh", "-c", "/bin/sleep 8 & echo $! > detached.pid; echo started"])
        let detachedStart = Date()
        let detachedRun = try LiveTaskLauncher(stopGrace: 0.1).launch(detached)
        detachedRun.resume()
        outcome = await detachedRun.waitForExit()
        expect(outcome.status == .succeeded && Date().timeIntervalSince(detachedStart) < 2.5, "leader exit completes the run even if a child holds stdout")
        let detachedPID = try readPID(h.work.appendingPathComponent("detached.pid"))
        let child = try #require(ProcessService.details(detachedPID), "expected a live child in the original group")
        let childEntry = ProcessEntry(pid: detachedPID, name: "sleep", owner: "", uid: child.pbi_uid,
                                      startedSeconds: child.pbi_start_tvsec, startedMicroseconds: child.pbi_start_tvusec)
        defer { try? ProcessService.terminate(childEntry, force: true) }
        try #require(child.pbi_pgid == UInt32(detachedRun.pid) && child.pbi_status != UInt32(SZOMB),
                     "expected a live child in the original group")
        expect(ProcessService.taskTree(leader: detachedRun.pid, startedSeconds: detachedRun.pidStartSeconds,
                                       startedMicroseconds: detachedRun.pidStartMicroseconds).isEmpty,
               "a reaped leader cannot seed a stop tree even if its original process group still exists")
        detachedRun.stop()
        try await Task.sleep(nanoseconds: 250_000_000)
        let survivor = ProcessService.details(detachedPID)
        expect(survivor?.pbi_status != UInt32(SZOMB) && survivor?.pbi_start_tvsec == child.pbi_start_tvsec
               && survivor?.pbi_start_tvusec == child.pbi_start_tvusec, "a completed run's stop handle leaves the surviving child alone")
        let busy = h.request(["/bin/sh", "-c", """
            /usr/bin/yes spill &
            writer=$!
            (/bin/sleep 3; kill "$writer" 2>/dev/null) >/dev/null 2>&1 &
            /bin/sleep 0.1
            exit 0
            """], timeout: 0.8, limit: 8192)
        let busyStart = Date()
        outcome = await (try h.start(busy)).waitForExit()
        expect(outcome.status == .succeeded && outcome.exitCode == 0 && Date().timeIntervalSince(busyStart) < 1.8,
               "continuous descendant output is bounded and the leader's exit determines the result")
    }

    /// Task runner: a missing executable is a clear launch failure
    @Test func missingExecutable() throws {
        let h = try RunnerHarness()
        // Missing executable: a clear launch failure, no crash.
        do {
            _ = try h.start(h.request(["missing-command-for-check"]))
            expect(false, "missing executable must fail")
        } catch {
            expect(error.localizedDescription.contains("not found"), "launch failure explains PATH: \(error)")
        }
    }

    /// adopted Stop proves unmarked descendants and leaves unverified peers untouched
    @Test func adoptedStopScope() async throws {
        let h = try RunnerHarness()
        let fixture = try ProcessFixture.path()
        let auditFixture = try h.start(h.request([fixture, "--hold-for-adoption"]))
        let auditTarget = ProcessEntry(pid: auditFixture.pid, name: "", owner: "", uid: getuid(),
                                       startedSeconds: auditFixture.pidStartSeconds,
                                       startedMicroseconds: auditFixture.pidStartMicroseconds)
        let supportsVerifiedSignals: Bool
        do {
            try ProcessService.signalVerified(auditTarget, SIGCONT)
            supportsVerifiedSignals = true
        } catch ProcessService.Failure.identitySignalUnavailable {
            supportsVerifiedSignals = false
        }
        if supportsVerifiedSignals {
            let differentBirth = ProcessEntry(pid: auditTarget.pid, name: "", owner: "", uid: getuid(),
                                              startedSeconds: auditTarget.startedSeconds + 1, startedMicroseconds: auditTarget.startedMicroseconds)
            do {
                try ProcessService.signalVerified(differentBirth, SIGCONT)
                Issue.record("strict signaling accepted a mismatched birth")
            } catch ProcessService.Failure.gone {}
        }
        auditFixture.stop()
        _ = await auditFixture.waitForExit()

        guard supportsVerifiedSignals else {
            print("SKIP: macOS did not provide an identity-bound signal for the owned fixture")
            let process = try h.start(h.request([fixture, "--hold-for-adoption"]))
            let recovered = try #require(LiveTaskLauncher(stopGrace: 0.05)
                .adopt(pid: process.pid, seconds: process.pidStartSeconds, microseconds: process.pidStartMicroseconds,
                       timeout: 30, logURL: nil))
            recovered.stop()
            try await waitForFixture { recovered.tail(8).contains { $0.contains("Cleanup incomplete") } }
            expect(alive(process.pid), "unavailable identity-bound signaling leaves the live process untouched")
            process.stop()
            let result = await recovered.waitForExit()
            expect(result.status == .interrupted && result.summary?.contains("identity-bound signaling") == true,
                   "the cleanup issue remains in the final result")
            return
        }

        for stopByUser in [true, false] {
            let ready = h.work.appendingPathComponent("adopted-ready-\(stopByUser)")
            let childFile = h.work.appendingPathComponent("adopted-child-\(stopByUser).pid")
            let command = h.request(["/bin/sh", "-c", """
                trap 'trap "" TERM; "$1" --hold-for-adoption </dev/null >/dev/null 2>&1 & echo $! > "$2"; exit 0' TERM
                echo ready > "$3"
                i=0; while [ "$i" -lt 60 ]; do /bin/sleep 0.05; i=$((i+1)); done
                """, "fixture", fixture, childFile.path, ready.path])
            let leader = try h.start(command)
            for _ in 0..<100 where !FileManager.default.fileExists(atPath: ready.path) {
                try await Task.sleep(for: .milliseconds(10))
            }
            expect(FileManager.default.fileExists(atPath: ready.path), "adopted fixture installed its TERM handler")
            let recoveryLauncher = LiveTaskLauncher(stopGrace: 0.2)
            let recovered = try #require(recoveryLauncher.adopt(pid: leader.pid, seconds: leader.pidStartSeconds,
                                                                microseconds: leader.pidStartMicroseconds,
                                                                timeout: stopByUser ? 30 : 0.1, logURL: nil, marker: command.marker),
                                         "live leader could not be adopted")
            let began = ContinuousClock.now
            if stopByUser { recovered.stop() }
            let recoveredOutcome = await recovered.waitForExit()
            let child = try readPID(childFile)
            expect(recoveredOutcome.status == .interrupted && !alive(child)
                   && recoveredOutcome.summary?.contains(stopByUser ? "Stop requested" : "Timeout reached") == true
                   && recoveredOutcome.summary?.contains("Detached descendants could not be ruled out") == true,
                   "adopted termination waits for the late group child and reports the scope: \(recoveredOutcome)")
            expect(ContinuousClock.now - began >= .milliseconds(190) && recovered.endedAt == recoveredOutcome.endedAt,
                   "the leader exit is recorded separately from the grace period")
        }

        // A late unmarked child can be verified through its retained parent
        // only when the child is observed. A new session can escape sampling.
        for detached in [false, true] {
            let childFile = h.work.appendingPathComponent("unmarked-descendant-\(detached).pid")
            let ready = h.work.appendingPathComponent("unmarked-parent-ready-\(detached)")
            let mode = detached ? "--spawn-detached-after-leader" : "--spawn-unmarked-after-leader"
            let command = h.request(["/bin/sh", "-c", """
                trap 'exit 0' TERM
                (trap '' TERM; exec "$1" "$4" "$$" "$2" "$3") </dev/null >/dev/null 2>&1 &
                i=0; while [ "$i" -lt 60 ]; do /bin/sleep 0.05; i=$((i+1)); done
                """, "fixture", fixture, childFile.path, ready.path, mode])
            let root = try h.start(command)
            defer { root.stop() }
            try await waitForFixture { FileManager.default.fileExists(atPath: ready.path) }
            let recovered = try #require(LiveTaskLauncher(stopGrace: 0.8)
                .adopt(pid: root.pid, seconds: root.pidStartSeconds, microseconds: root.pidStartMicroseconds,
                       timeout: 30, logURL: nil, marker: nil))
            recovered.stop()
            try await waitForFixture { FileManager.default.fileExists(atPath: childFile.path) }
            let child = try readPID(childFile)
            expect(alive(child) && ProcessService.processArguments(child, capacity: ProcessService.argumentBufferCapacity()).taskRun == nil,
                   "the late fixture child has no readable marker")
            let result = await recovered.waitForExit()
            expect(result.status == .interrupted && result.summary?.contains("Detached descendants could not be ruled out") == true,
                   "adopted cleanup reports the scope when the observed processes exit")
            if detached {
                expect(alive(child) && ProcessService.details(child)?.pbi_pgid == UInt32(child),
                       "the unobserved new-session child outlives scoped cleanup")
            } else {
                expect(!alive(child), "a verified parent proves ownership of the observed unmarked child")
            }
        }

        // A still-live original member alone cannot authorize signals to a
        // peer first seen after the leader's identity disappears.
        do {
            let ready = h.work.appendingPathComponent("unverified-peer-anchor-ready")
            let command = h.request(["/bin/sh", "-c", """
                trap 'exit 0' TERM
                (trap '' TERM; exec "$1" --hold-for-adoption) </dev/null >/dev/null 2>&1 &
                echo ready > "$2"
                i=0; while [ "$i" -lt 60 ]; do /bin/sleep 0.05; i=$((i+1)); done
                """, "fixture", fixture, ready.path])
            let root = try h.start(command)
            defer { root.stop() }
            try await waitForFixture { FileManager.default.fileExists(atPath: ready.path) }
            let recovered = try #require(LiveTaskLauncher(stopGrace: 0.8)
                .adopt(pid: root.pid, seconds: root.pidStartSeconds, microseconds: root.pidStartMicroseconds,
                       timeout: 30, logURL: nil, marker: command.marker))
            recovered.stop()
            try await waitForFixture { ProcessService.details(root.pid) == nil }
            let peer = try spawnUnmarkedHold(group: root.pid)
            defer {
                // Our direct child is unreaped, so its PID cannot be recycled here.
                Darwin.kill(peer, SIGKILL)
                while waitpid(peer, nil, 0) < 0 && errno == EINTR {}
            }
            let result = await recovered.waitForExit()
            expect(result.status == .interrupted && alive(peer), "the unverified peer must remain untouched: \(result)")
            expect(result.summary?.contains("Cleanup incomplete") == true && result.summary?.contains(String(peer)) == true
                   && result.summary?.contains("All processes") == true, "incomplete cleanup identifies the surviving candidate")
        }
    }

    /// Task runner: adoption after a restart checks identity, refuses a non-regular log and ends as interrupted
    @Test func adoptionAfterRestart() async throws {
        let h = try RunnerHarness()
        // Adoption after a restart: identity checked, outcome is "interrupted" with unknown code.
        let orphan = h.request(["/bin/sleep", "1"])
        let orphanRun = try h.start(orphan)
        let fifo = h.work.appendingPathComponent("not-a-run-log")
        expect(mkfifo(fifo.path, 0o600) == 0, "prepare non-regular log fixture")
        let fifoReader = open(fifo.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        expect(fifoReader >= 0, "open the fixture so an append would otherwise succeed")
        defer { close(fifoReader) }
        do {
            _ = try TaskLogWriter(url: fifo, limit: 1024, append: true)
            Issue.record("adopted log unexpectedly opened a FIFO")
        } catch TaskStore.Failure.notRegularFile {}

        let adopted = h.launcher.adopt(pid: orphanRun.pid, seconds: orphanRun.pidStartSeconds, microseconds: orphanRun.pidStartMicroseconds,
                                       timeout: 30, logURL: orphan.logURL)
        expect(h.launcher.adopt(pid: orphanRun.pid, seconds: orphanRun.pidStartSeconds + 1, microseconds: 0, timeout: 30, logURL: nil) == nil,
               "a different process with the same PID is not adopted")
        let adoptedRun = try #require(adopted, "a live run can be adopted")
        let outcome = await adoptedRun.waitForExit()
        expect(outcome.status == .interrupted && adoptedRun.endedAt == outcome.endedAt, "adopted run ends as interrupted: \(outcome)")
        _ = await orphanRun.waitForExit()
    }

    /// Task runner: nothing runs before resume(), abort never resumes, the footer excludes suspended time,
    /// recovery leaves a stopped process alone
    @Test func suspendedStartAndResume() async throws {
        let h = try RunnerHarness()
        // Suspended start: nothing runs before resume(), and aborting the owned child never resumes it.
        let marker = h.work.appendingPathComponent("ran-\(UUID().uuidString)").path
        let abortedRequest = h.request(["/usr/bin/touch", marker], timeout: 0.05)
        let neverStarted = try h.launcher.launch(abortedRequest)
        try await Task.sleep(nanoseconds: 150_000_000)
        neverStarted.abortBeforeResume()
        expect(!alive(neverStarted.pid) && !FileManager.default.fileExists(atPath: marker),
               "aborting before resume kills and reaps without executing the command, even after its timeout")
        _ = await neverStarted.waitForExit()
        expect(h.log(abortedRequest).contains(" before resume:"), "an aborted child has no execution duration")
        let resumedRequest = h.request(["/usr/bin/touch", marker])
        let delayed = try h.launcher.launch(resumedRequest)
        let beforeSuspension = Date()
        try await Task.sleep(for: .seconds(1))
        let beforeResume = Date()
        delayed.resume()
        let afterResume = Date()
        let resumedOutcome = await delayed.waitForExit()
        expect(FileManager.default.fileExists(atPath: marker), "resume() lets it run")
        let runLog = h.log(resumedRequest)
        expect(runLog.contains("# preparing ") && !runLog.contains("# started "), "the header describes preparation")
        let footer = try #require(runLog.split(whereSeparator: \.isNewline).last { $0.hasPrefix("# finished ") })
        let fields = footer.split(separator: " ")
        let after = try #require(fields.firstIndex(of: "after"))
        let seconds = try #require(Double(fields[after + 1]))
        let exit = try #require(resumedOutcome.endedAt)
        expect(beforeResume.timeIntervalSince(beforeSuspension) >= 0.8
               && seconds >= max(0, exit.timeIntervalSince(afterResume)) - 0.051
               && seconds <= max(0, exit.timeIntervalSince(beforeResume)) + 0.051,
               "footer duration excludes suspended time and matches the release-to-exit interval")
        let selfStopped = try h.start(h.request(["/bin/sh", "-c", "echo ran > self-stopped; kill -STOP $$; /bin/sleep 0.1"]))
        for _ in 0..<100 where ProcessService.details(selfStopped.pid)?.pbi_status != UInt32(SSTOP) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        expect(FileManager.default.fileExists(atPath: h.work.appendingPathComponent("self-stopped").path)
               && ProcessService.details(selfStopped.pid)?.pbi_status == UInt32(SSTOP), "the stopped command already executed user code")
        expect(h.launcher.adopt(pid: selfStopped.pid, seconds: selfStopped.pidStartSeconds,
                               microseconds: selfStopped.pidStartMicroseconds, timeout: 0, logURL: nil) == nil,
               "recovery keeps its hands off a stopped process")
        expect(kill(selfStopped.pid, SIGCONT) == 0, "the stopped process was left alone")
        _ = await selfStopped.waitForExit()
    }

    /// Task runner: log retention keeps the newest `logsPerTask` by absolute start and protects the active log
    @Test func logRetention() throws {
        let h = try RunnerHarness()
        let store = h.store
        // The first logsPerTask - 1 logs have newer starts. Of the two fall-back runs, keep the
        // later absolute start even though its local timestamp sorts before the first.
        let retention = TaskDefinition(name: "r", executable: "/bin/echo", workingDirectory: h.work.path, schedule: .interval(minutes: 1))
        let retentionDir = store.logDirectory(retention.id)
        let firstStart = try #require(ISO8601DateFormatter().date(from: "2026-10-25T00:55:00Z"))
        let secondStart = try #require(ISO8601DateFormatter().date(from: "2026-10-25T01:05:00Z"))
        let older = retentionDir.appendingPathComponent("20261025-025500-first.log")
        let newer = retentionDir.appendingPathComponent("20261025-020500-second.log")
        for (file, startedAt) in [(older, firstStart), (newer, secondStart)] {
            try store.write(Data("x".utf8), to: file)
            try FileManager.default.setAttributes([.creationDate: startedAt], ofItemAtPath: file.path)
        }
        let newLog = store.runLogURL(taskID: retention.id, creationID: nil, runID: "new", startedAt: secondStart + 1)
        for index in 0..<(TaskStore.logsPerTask - 1) {
            let file = store.runLogURL(taskID: retention.id, creationID: nil, runID: "n\(index)", startedAt: secondStart + Double(index + 1))
            try store.write(Data("x".utf8), to: file)
            // File birth and modification time disagree with the stored absolute start.
            try FileManager.default.setAttributes([.creationDate: firstStart - 60], ofItemAtPath: file.path)
        }
        expect(newLog.lastPathComponent.hasPrefix("20261025-010501.000Z"), "new names encode a UTC start")
        store.pruneLogs(retention.id)
        let kept = try FileManager.default.contentsOfDirectory(atPath: retentionDir.path)
        expect(kept.count == TaskStore.logsPerTask && !kept.contains(older.lastPathComponent) && kept.contains(newer.lastPathComponent),
               "keeps the newest logsPerTask by absolute start across the repeated hour")

        try store.write(Data("old active log".utf8), to: older)
        try FileManager.default.setAttributes([.creationDate: firstStart], ofItemAtPath: older.path)
        store.pruneLogs(retention.id, keep: [older.path])
        let keepingActive = try FileManager.default.contentsOfDirectory(atPath: retentionDir.path)
        expect(keepingActive.count == TaskStore.logsPerTask && keepingActive.contains(older.lastPathComponent) && !keepingActive.contains(newer.lastPathComponent),
               "the active log is protected within the retention limit")
    }

    /// A state file with more runs than the limit (written by an older build) loads with only the newest ones.
    @Test func historyTrimmedOnLoad() throws {
        let h = try RunnerHarness()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var runtime = TaskRuntimeState(anchor: start)
        runtime.history = (0..<(TaskRuntimeState.historyLimit + 20)).map {
            RunRecord(id: "r\($0)", trigger: .manual, startedAt: start + Double($0) * 60, duration: 1, status: .succeeded)
        }
        try h.store.save(TaskStateFile(tasks: ["t": runtime]))
        let loaded = try #require(try h.store.loadState().file.tasks["t"]?.history)
        expect(loaded.map(\.id) == runtime.history.suffix(TaskRuntimeState.historyLimit).map(\.id), "keeps the newest \(TaskRuntimeState.historyLimit)")
    }
}

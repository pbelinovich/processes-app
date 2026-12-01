import Foundation
import Darwin

/// Everything needed to start one run. The environment is complete: nothing is inherited from the app.
struct LaunchRequest: Sendable {
    let taskID: String
    let runID: String
    let name: String
    let argv: [String]
    let workingDirectory: String
    let environment: [String: String]
    let timeout: TimeInterval
    let logURL: URL
    static let defaultMaxLogBytes = 5 * 1_048_576
    var maxLogBytes = Self.defaultMaxLogBytes
    /// Extra header lines, e.g. a network wait that timed out.
    var notes: [String] = []

    /// Environment variable that marks every process of a run (inherited by its children).
    static let markerKey = "PROCESSES_TASK_RUN"
    var marker: String { "\(taskID)/\(runID)" }

    static func environment(for task: TaskDefinition, runID: String,
                            base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        // Only identity and locale come from the app; agent session markers and the app's PATH do not.
        var environment: [String: String] = [:]
        for key in ["HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE", "__CF_USER_TEXT_ENCODING"] {
            if let value = base[key] { environment[key] = value }
        }
        environment["HOME"] = environment["HOME"] ?? NSHomeDirectory()
        environment["PATH"] = task.effectivePath
        environment.merge(task.environment) { _, task in task }
        environment[markerKey] = "\(task.id)/\(runID)"
        return environment
    }
}

struct RunOutcome: Equatable, Sendable {
    var status: RunStatus
    var exitCode: Int32? = nil
    var signal: Int32? = nil
    var summary: String? = nil
    var endedAt: Date? = nil
}

/// A run in progress, started by this app instance or adopted after a restart.
protocol RunningTask: AnyObject, Sendable {
    var pid: pid_t { get }
    var pidStartSeconds: UInt64 { get }
    var pidStartMicroseconds: UInt64 { get }
    /// Time exit was observed, available even if output is still being drained.
    var endedAt: Date? { get }
    /// Last lines of output, newest last.
    func tail(_ count: Int) -> [String]
    /// Runs start suspended so their PID is saved before any user code executes; this lets them go.
    func resume()
    /// Kill and reap a just-launched child without letting its command execute.
    func abortBeforeResume()
    /// Polite signal to the whole group, then force after the grace period.
    func stop()
    func waitForExit() async -> RunOutcome
}

extension RunningTask {
    var endedAt: Date? { nil }
}

struct LaunchFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

protocol TaskLauncher: Sendable {
    /// Starts the run suspended; call resume() once its identity is saved.
    func launch(_ request: LaunchRequest) throws -> any RunningTask
    /// Watches a verified process this instance did not start. A stopped process may or may not
    /// have executed user code, so it is left alone and reported as interrupted by the caller.
    func adopt(pid: pid_t, seconds: UInt64, microseconds: UInt64, timeout: TimeInterval, logURL: URL?) -> (any RunningTask)?
}

struct LiveTaskLauncher: TaskLauncher {
    var stopGrace: TimeInterval = 5

    func launch(_ request: LaunchRequest) throws -> any RunningTask {
        try LiveTaskProcess.start(request, grace: stopGrace)
    }

    func adopt(pid: pid_t, seconds: UInt64, microseconds: UInt64, timeout: TimeInterval, logURL: URL?) -> (any RunningTask)? {
        AdoptedTaskProcess(pid: pid, seconds: seconds, microseconds: microseconds, timeout: timeout, logURL: logURL, grace: stopGrace)
    }
}

/// Signals a run's process group and every descendant, reusing the identity-checked tree stop.
enum TaskTermination {
    /// Members of the group plus descendants of the leader, captured before any signal.
    static func tree(leader: pid_t) -> [ProcessEntry] {
        let capacity = max(Int(proc_listallpids(nil, 0)) + 256, 1024)
        var pids = [pid_t](repeating: 0, count: capacity)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        var entries: [pid_t: ProcessEntry] = [:]
        for pid in pids.prefix(Int(max(0, count))) where pid > 1 {
            guard let info = ProcessService.details(pid) else { continue }
            entries[pid] = ProcessEntry(pid: pid, name: "", owner: "", uid: info.pbi_uid,
                                        startedSeconds: info.pbi_start_tvsec, startedMicroseconds: info.pbi_start_tvusec,
                                        parentPID: pid_t(info.pbi_ppid), processGroup: pid_t(info.pbi_pgid))
        }
        var result = entries.values.filter { $0.processGroup == leader || $0.pid == leader }
        var frontier = Set(result.map(\.pid))
        var seen = frontier
        while !frontier.isEmpty {
            let children = entries.values.filter { frontier.contains($0.parentPID) && !seen.contains($0.pid) }
            frontier = Set(children.map(\.pid))
            seen.formUnion(frontier)
            result += children
        }
        return result
    }
}

/// Appends timestamped lines; stops writing (but keeps draining) at the size limit.
final class TaskLogWriter: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32
    private var written = 0
    private let limit: Int
    private let footerReserve: Int
    private let truncationNote: String
    private let truncationReserve: Int
    private var noteBudget: Int
    private var truncated = false
    private var tailLines: [String] = []
    /// Last non-empty line per stream: the two pipes are read independently, so their relative order is approximate.
    private var lastLines: [String: String] = [:]

    init(url: URL, limit: Int, append: Bool = false) throws {
        try TaskStore.prepareDirectory(url.deletingLastPathComponent())
        fd = open(url.path, O_WRONLY | O_CREAT | O_CLOEXEC | (append ? O_APPEND : O_EXCL), 0o600)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        if append { written = max(0, Int(lseek(fd, 0, SEEK_END))) }
        self.limit = max(0, limit)
        footerReserve = min(512, self.limit / 4)
        noteBudget = min(16 * 1024, self.limit / 4)
        truncationNote = "output exceeded \(self.limit / 1_048_576) MB; the rest of this run's output was not saved"
        truncationReserve = min(truncationNote.utf8.count + 3, self.limit / 4)
    }

    static func timestamp(_ date: Date = Date()) -> String {
        var seconds = time_t(date.timeIntervalSince1970)
        var parts = tm()
        localtime_r(&seconds, &parts)
        let millis = Int((date.timeIntervalSince1970 - floor(date.timeIntervalSince1970)) * 1000)
        return String(format: "%04d-%02d-%02d %02d:%02d:%02d.%03d", parts.tm_year + 1900, parts.tm_mon + 1, parts.tm_mday,
                      parts.tm_hour, parts.tm_min, parts.tm_sec, millis)
    }

    func note(_ text: String) {
        lock.lock(); defer { lock.unlock() }
        let available = min(4096, noteBudget, limit - written - footerReserve - truncationReserve)
        let before = written
        writeNote(text, available: available)
        noteBudget -= written - before
    }

    func footer(_ text: String) {
        lock.lock(); defer { lock.unlock() }
        writeNote(text, available: min(footerReserve, limit - written))
    }

    func line(_ text: String, stream: String) {
        lock.lock(); defer { lock.unlock() }
        let clean = text.hasSuffix("\r") ? String(text.dropLast()) : text
        tailLines.append(clean)
        if tailLines.count > 200 { tailLines.removeFirst(tailLines.count - 200) }
        if !clean.trimmingCharacters(in: .whitespaces).isEmpty { lastLines[stream] = clean }
        guard !truncated else { return }
        let entry = "\(Self.timestamp()) \(stream) \(clean)\n"
        if entry.utf8.count > limit - written - footerReserve - truncationReserve {
            truncated = true
            writeNote(truncationNote, available: min(truncationReserve, limit - written - footerReserve))
            return
        }
        raw(entry)
    }

    func tail(_ count: Int) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return Array(tailLines.suffix(count))
    }

    var statusLine: String? {
        lock.lock(); defer { lock.unlock() }
        // stdout's final line wins; a STATUS printed last to stderr also counts.
        guard let lastLine = [lastLines["out"], lastLines["err"]].compactMap({ $0 }).first(where: { $0.hasPrefix("STATUS:") }) else { return nil }
        let text = lastLine.dropFirst("STATUS:".count).trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : String(text.prefix(200))
    }

    func close() {
        lock.lock(); defer { lock.unlock() }
        if fd >= 0 { Darwin.close(fd); fd = -1 }
    }

    private func writeNote(_ text: String, available: Int) {
        guard available >= 3 else { return }
        let bytes = text.utf8
        let bodyBudget = available - 3 // "# " and newline
        if bytes.count <= bodyBudget {
            raw("# " + text + "\n")
            return
        }
        let suffix = bodyBudget >= 3 ? "…" : ""
        var end = bytes.index(bytes.startIndex, offsetBy: bodyBudget - suffix.utf8.count)
        while end > bytes.startIndex && bytes[end] & 0xc0 == 0x80 { end = bytes.index(before: end) }
        raw("# " + String(decoding: bytes[..<end], as: UTF8.self) + suffix + "\n")
    }

    private func raw(_ text: String) {
        guard fd >= 0 else { return }
        let data = Array(text.utf8)
        var offset = 0
        while offset < data.count {
            let result = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!.advanced(by: offset), $0.count - offset) }
            if result <= 0 { if result < 0 && errno == EINTR { continue }; return }
            written += result
            offset += result
        }
    }
}

final class LiveTaskProcess: RunningTask, @unchecked Sendable {
    let pid: pid_t
    let pidStartSeconds: UInt64
    let pidStartMicroseconds: UInt64
    private let log: TaskLogWriter
    private let grace: TimeInterval
    private let timeout: TimeInterval
    private let started = Date()
    private let lock = NSLock()
    private let leaderReaped = DispatchGroup()
    private let escalation = DispatchGroup()
    private var reason: RunStatus?
    private var exitTime: Date?
    /// While false the leader is at most a zombie, so its PID (and group ID) cannot be reused.
    private var reaped = false
    private var outcome: RunOutcome?
    private var waiters: [CheckedContinuation<RunOutcome, Never>] = []
    private var stopping = false
    private var escalated = false
    private var resumed = false

    private init(pid: pid_t, log: TaskLogWriter, grace: TimeInterval, timeout: TimeInterval) {
        self.pid = pid
        self.log = log
        self.grace = grace
        self.timeout = timeout
        let info = ProcessService.details(pid)
        pidStartSeconds = info?.pbi_start_tvsec ?? 0
        pidStartMicroseconds = info?.pbi_start_tvusec ?? 0
    }

    static func start(_ request: LaunchRequest, grace: TimeInterval) throws -> LiveTaskProcess {
        guard !request.argv.contains(where: \.containsNUL),
              !request.workingDirectory.containsNUL, !request.logURL.path.containsNUL,
              !request.environment.contains(where: { $0.key.containsNUL || $0.value.containsNUL }) else {
            throw LaunchFailure(message: "The command, paths and environment must not contain NUL characters.")
        }
        let log: TaskLogWriter
        do { log = try TaskLogWriter(url: request.logURL, limit: request.maxLogBytes) }
        catch { throw LaunchFailure(message: "Could not create the log: \(error.localizedDescription)") }
        log.note("Processes task “\(request.name)”, run \(request.runID)")
        log.note("started \(TaskLogWriter.timestamp())")
        log.note("command: " + request.argv.map(Self.quoted).joined(separator: " "))
        log.note("folder: \(request.workingDirectory)")
        request.notes.forEach { log.note($0) }
        // Environment values are never written to the log.

        func fail(_ message: String) -> LaunchFailure {
            log.footer("could not start: \(message)")
            log.close()
            return LaunchFailure(message: message)
        }
        guard let executable = request.argv.first, executable.hasPrefix("/") else {
            throw fail("“\(request.argv.first ?? "")” was not found in PATH.")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: request.workingDirectory, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw fail("The working folder \(request.workingDirectory) does not exist.")
        }
        var outPipe: [Int32] = [-1, -1], errPipe: [Int32] = [-1, -1], wakePipe: [Int32] = [-1, -1]
        guard pipe(&outPipe) == 0 else { throw fail(String(cString: strerror(errno))) }
        guard pipe(&errPipe) == 0 else {
            outPipe.forEach { close($0) }
            throw fail(String(cString: strerror(errno)))
        }
        guard pipe(&wakePipe) == 0 else {
            let message = String(cString: strerror(errno))
            (outPipe + errPipe).forEach { close($0) }
            throw fail(message)
        }
        for fd in [outPipe[0], errPipe[0]] + wakePipe { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        // The reader may already be gone when the wake byte is written.
        _ = fcntl(wakePipe[1], F_SETNOSIGPIPE, 1)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, outPipe[1], 1)
        posix_spawn_file_actions_adddup2(&actions, errPipe[1], 2)
        posix_spawn_file_actions_addchdir_np(&actions, request.workingDirectory)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // Own process group for group signals; default signal handling; no inherited descriptors.
        // Suspended start: the scheduler saves the PID before the command can do anything.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK |
                                                    POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_START_SUSPENDED))
        posix_spawnattr_setpgroup(&attributes, 0)
        var defaults = sigset_t()
        sigfillset(&defaults)
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        var mask = sigset_t()
        sigemptyset(&mask)
        posix_spawnattr_setsigmask(&attributes, &mask)

        let argv = request.argv.map { strdup($0) } + [nil]
        let envp = request.environment.sorted { $0.key < $1.key }.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, executable, &actions, &attributes, argv, envp)
        close(outPipe[1])
        close(errPipe[1])
        guard result == 0 else {
            close(outPipe[0])
            close(errPipe[0])
            wakePipe.forEach { close($0) }
            throw fail("\(executable): \(String(cString: strerror(result)))")
        }
        log.note("pid \(pid)")
        let process = LiveTaskProcess(pid: pid, log: log, grace: grace, timeout: request.timeout)
        process.run(out: outPipe[0], err: errPipe[0], wake: wakePipe)
        return process
    }

    private func run(out: Int32, err: Int32, wake: [Int32]) {
        leaderReaped.enter()
        let readerDone = DispatchSemaphore(value: 0)
        let log = self.log
        let drainTime = min(0.2, max(0, grace))
        let reader = Thread {
            Self.read(out: out, err: err, wake: wake[0], drainTime: drainTime, log: log)
            close(out); close(err); close(wake[0])
            readerDone.signal()
        }
        reader.name = "task-output-\(pid)"
        reader.start()
        let waiter = Thread { [self] in
            // Wait for exit without reaping, so the PID stays reserved while stop() may still signal the group.
            // Never block while holding the lock: resume() and stop() need it.
            var info = siginfo_t()
            var waitFailed: Int32 = 0
            while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) != 0 {
                if errno == EINTR { continue }
                waitFailed = errno
                break
            }
            let observedExit = waitFailed == 0 ? Date() : nil
            if waitFailed != 0 { log.note("waitid failed (\(String(cString: strerror(waitFailed)))); polling for exit") }
            var status: Int32 = 0
            var exitKnown = false
            var wakeWriter = wake[1]
            func wakeReader() {
                guard wakeWriter >= 0 else { return }
                _ = write(wakeWriter, "x", 1)
                close(wakeWriter)
                wakeWriter = -1
            }
            while true {
                lock.lock()
                if stopping && !escalated {
                    // Keep the leader's PID reserved so escalation can still signal the old group.
                    let exited = waitFailed == 0 || ProcessService.details(pid)?.pbi_status == UInt32(SZOMB)
                    if exited { exitTime = exitTime ?? observedExit ?? Date() }
                    lock.unlock()
                    if exited {
                        wakeReader()
                        escalation.wait()
                    } else {
                        usleep(50_000)
                    }
                    continue
                }
                let result = waitpid(pid, &status, WNOHANG)
                let error = errno
                if result == pid || (result < 0 && error != EINTR) {
                    exitKnown = result == pid
                    exitTime = exitTime ?? observedExit ?? Date()
                    reaped = true
                    lock.unlock()
                    leaderReaped.leave()
                    break
                }
                lock.unlock()
                usleep(50_000)
            }
            // Drain available output, with a deadline even if descendants keep both pipes busy.
            wakeReader()
            readerDone.wait()
            finish(status: exitKnown ? status : nil)
        }
        waiter.name = "task-wait-\(pid)"
        waiter.start()
    }

    private static func read(out: Int32, err: Int32, wake: Int32, drainTime: TimeInterval, log: TaskLogWriter) {
        var fds = [pollfd(fd: out, events: Int16(POLLIN), revents: 0), pollfd(fd: err, events: Int16(POLLIN), revents: 0),
                   pollfd(fd: wake, events: Int16(POLLIN), revents: 0)]
        var pending: [[UInt8]] = [[], []]
        var open = [true, true]
        var buffer = [UInt8](repeating: 0, count: 65_536)
        func flush(_ index: Int, all: Bool) {
            let stream = index == 0 ? "out" : "err"
            var start = pending[index].startIndex
            while let newline = pending[index][start...].firstIndex(of: 10) {
                log.line(String(decoding: pending[index][start..<newline], as: UTF8.self), stream: stream)
                start = newline + 1
            }
            if start > 0 { pending[index].removeFirst(start) }
            // Very long lines are split instead of buffered without bound.
            if all || pending[index].count > 16_384, !pending[index].isEmpty {
                log.line(String(decoding: pending[index], as: UTF8.self), stream: stream)
                pending[index].removeAll()
            }
        }
        var drainDeadline: DispatchTime?
        while open[0] || open[1] {
            if let drainDeadline, DispatchTime.now() >= drainDeadline { break }
            for index in fds.indices { fds[index].fd = index < 2 && !open[index] ? -1 : fds[index].fd; fds[index].revents = 0 }
            let ready = poll(&fds, nfds_t(fds.count), drainDeadline == nil ? -1 : 0)
            if ready < 0 { if errno == EINTR { continue }; break }
            if ready == 0 { break } // drained after wake
            if fds[2].revents != 0 { drainDeadline = .now() + drainTime; fds[2].fd = -1 }
            for index in 0..<2 where open[index] && fds[index].revents != 0 {
                let count = buffer.withUnsafeMutableBytes { Darwin.read(fds[index].fd, $0.baseAddress, $0.count) }
                if count > 0 {
                    pending[index].append(contentsOf: buffer[..<count])
                    flush(index, all: false)
                } else if count == 0 || (errno != EINTR && errno != EAGAIN) {
                    open[index] = false
                }
            }
        }
        flush(0, all: true)
        flush(1, all: true)
    }

    private func finish(status: Int32?) {
        lock.lock()
        let reason = self.reason
        let endedAt = exitTime
        lock.unlock()
        var result: RunOutcome
        let exited = status.map { $0 & 0x7f == 0 } == true
        let code = status.map { ($0 >> 8) & 0xff }
        let signal = status.map { $0 & 0x7f }
        switch reason {
        case .some(let reason): result = RunOutcome(status: reason)
        case .none where exited && code == 0: result = RunOutcome(status: .succeeded)
        case .none where status == nil: result = RunOutcome(status: .interrupted)
        case .none: result = RunOutcome(status: .failed)
        }
        if exited { result.exitCode = code } else { result.signal = signal }
        result.summary = log.statusLine
        result.endedAt = endedAt
        let duration = (endedAt ?? Date()).timeIntervalSince(started)
        let detail = result.exitCode.map { ", exit \($0)" } ?? result.signal.map { ", signal \($0)" } ?? ", exit code unknown"
        log.footer("finished \(TaskLogWriter.timestamp()) after \(String(format: "%.1f", duration)) s: \(result.status.rawValue)"
                 + detail)
        log.close()
        lock.lock()
        outcome = result
        let pending = waiters
        waiters = []
        lock.unlock()
        pending.forEach { $0.resume(returning: result) }
    }

    func tail(_ count: Int) -> [String] { log.tail(count) }

    var endedAt: Date? {
        lock.lock(); defer { lock.unlock() }
        return exitTime
    }

    func resume() {
        lock.lock(); defer { lock.unlock() }
        guard !reaped, !resumed else { return }
        resumed = true
        kill(pid, SIGCONT)
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
            self?.terminate(reason: .timedOut)
        }
    }

    func abortBeforeResume() {
        lock.lock()
        guard !resumed else { lock.unlock(); return }
        if !reaped { kill(pid, SIGKILL) }
        lock.unlock()
        leaderReaped.wait()
    }

    func stop() { terminate(reason: .stopped) }

    private func terminate(reason: RunStatus) {
        lock.lock()
        guard resumed, !reaped, !stopping, ProcessService.details(pid)?.pbi_status != UInt32(SZOMB) else {
            lock.unlock()
            return
        }
        stopping = true
        self.reason = reason
        escalation.enter()
        let tree = TaskTermination.tree(leader: pid)
        killpg(pid, SIGTERM)
        // A stopped group can handle SIGTERM once continued.
        killpg(pid, SIGCONT)
        lock.unlock()
        let deadline = DispatchTime.now() + grace
        for entry in tree where entry.processGroup != pid {
            try? ProcessService.terminate(entry)
        }
        DispatchQueue.global().asyncAfter(deadline: deadline) { [self] in
            lock.lock()
            killpg(pid, SIGKILL)
            // Keep identity checks for descendants outside the original group.
            for entry in tree where entry.processGroup != pid || ProcessService.details(entry.pid)?.pbi_pgid != UInt32(pid) {
                try? ProcessService.terminate(entry, force: true)
            }
            escalated = true
            lock.unlock()
            escalation.leave()
        }
        log.note(reason == .timedOut ? "timeout reached; stopping the process group" : "stop requested; stopping the process group")
    }

    func waitForExit() async -> RunOutcome {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let outcome { lock.unlock(); continuation.resume(returning: outcome); return }
            waiters.append(continuation)
            lock.unlock()
        }
    }

    static func quoted(_ argument: String) -> String {
        guard argument.isEmpty || argument.contains(where: { $0.isWhitespace || "\"'\\$`;&|<>()*?[]{}#~!".contains($0) }) else { return argument }
        return "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// A run that outlived an app crash. Its exit code cannot be read (it is no longer our child).
final class AdoptedTaskProcess: RunningTask, @unchecked Sendable {
    let pid: pid_t
    let pidStartSeconds: UInt64
    let pidStartMicroseconds: UInt64
    private let grace: TimeInterval
    private let lock = NSLock()
    private var reason: RunStatus?
    private var outcome: RunOutcome?
    private var waiters: [CheckedContinuation<RunOutcome, Never>] = []
    private var source: DispatchSourceProcess?
    private var poll: DispatchSourceTimer?
    private let log: TaskLogWriter?

    init?(pid: pid_t, seconds: UInt64, microseconds: UInt64, timeout: TimeInterval, logURL: URL?, grace: TimeInterval) {
        guard pid > 1, seconds > 0, let info = ProcessService.details(pid), info.pbi_uid == getuid(),
              info.pbi_start_tvsec == seconds, info.pbi_start_tvusec == microseconds,
              info.pbi_status != UInt32(SSTOP), info.pbi_status != UInt32(SZOMB) else { return nil }
        self.pid = pid
        pidStartSeconds = seconds
        pidStartMicroseconds = microseconds
        self.grace = grace
        log = logURL.flatMap { try? TaskLogWriter(url: $0, limit: LaunchRequest.defaultMaxLogBytes, append: true) }
        log?.note("\(TaskLogWriter.timestamp()) the app restarted; output after this point was not captured")
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
        source.setEventHandler { [weak self] in self?.check() }
        source.resume()
        self.source = source
        // kqueue misses an exit that happened before registration; a slow poll covers it.
        let timer = DispatchSource.makeTimerSource(queue: .global())
        timer.schedule(deadline: .now() + 2, repeating: 2, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in self?.check() }
        timer.resume()
        poll = timer
        DispatchQueue.global().asyncAfter(deadline: .now() + max(0, timeout)) { [weak self] in self?.terminate(.timedOut) }
    }

    private var alive: Bool {
        guard let info = ProcessService.details(pid) else { return false }
        return info.pbi_uid == getuid() && info.pbi_start_tvsec == pidStartSeconds &&
            info.pbi_start_tvusec == pidStartMicroseconds && info.pbi_status != UInt32(SZOMB)
    }

    private func check() {
        guard !alive else { return }
        lock.lock()
        guard outcome == nil else { lock.unlock(); return }
        let result = RunOutcome(status: reason ?? .interrupted,
                                summary: reason == nil ? "The app restarted during this run; the exit code is unknown." : nil,
                                endedAt: Date())
        outcome = result
        let pending = waiters
        waiters = []
        source?.cancel()
        poll?.cancel()
        lock.unlock()
        log?.footer("finished \(TaskLogWriter.timestamp()): \(result.status.rawValue) (exit code unknown)")
        log?.close()
        pending.forEach { $0.resume(returning: result) }
    }

    func tail(_ count: Int) -> [String] { ["Output is not available: the app restarted during this run."] }

    var endedAt: Date? {
        lock.lock(); defer { lock.unlock() }
        return outcome?.endedAt
    }
    func resume() {}
    func abortBeforeResume() {}
    func stop() { terminate(.stopped) }

    private func terminate(_ reason: RunStatus) {
        lock.lock()
        guard outcome == nil, self.reason == nil else { lock.unlock(); return }
        self.reason = reason
        lock.unlock()
        guard alive else { check(); return }
        let tree = TaskTermination.tree(leader: pid)
        guard tree.contains(where: {
            $0.pid == pid && $0.uid == getuid() &&
                $0.startedSeconds == pidStartSeconds && $0.startedMicroseconds == pidStartMicroseconds
        }), alive else { check(); return }
        let grace = self.grace
        Task.detached { [weak self] in
            _ = await ProcessService.stop(tree, grace: grace)
            self?.check()
        }
    }

    func waitForExit() async -> RunOutcome {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let outcome { lock.unlock(); continuation.resume(returning: outcome); return }
            waiters.append(continuation)
            lock.unlock()
        }
    }
}

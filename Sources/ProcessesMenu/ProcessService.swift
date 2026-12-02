import Foundation
import Darwin

enum ProcessService {
    static func details(_ pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info
    }

    private static func processIDs() -> ArraySlice<pid_t> {
        // Leave room for processes created between the two calls.
        let capacity = max(Int(proc_listallpids(nil, 0)) + 256, 1024)
        var pids = [pid_t](repeating: 0, count: capacity)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        return pids.prefix(Int(max(0, count)))
    }

    private static func sampleBSD(_ pids: ArraySlice<pid_t>) -> [pid_t: proc_bsdinfo] {
        var result: [pid_t: proc_bsdinfo] = [:]
        result.reserveCapacity(pids.count)
        for pid in pids where pid > 0 { result[pid] = details(pid) }
        return result
    }

    /// Darwin can temporarily report the tracer as a traced process's parent.
    /// Its BSD snapshot reads PPID and tracing status separately. Require both
    /// samples to agree before using the displayed PPID as ownership evidence.
    static func parentEvidence(in info: proc_bsdinfo, comparedTo earlier: proc_bsdinfo?) -> ProcessParentObservation {
        let traced = UInt32(PROC_FLAG_TRACED)
        guard let earlier, ProcessGeneration(earlier) == ProcessGeneration(info),
              earlier.pbi_ppid == info.pbi_ppid, earlier.pbi_flags & traced == 0,
              info.pbi_flags & traced == 0 else { return .unverified }
        return .notSampled
    }

    /// Each child's PPID was read after the first sample and before the final parent read.
    /// Both samples must agree with the process generation included in the result.
    static func verifyParentObservations(_ entries: [ProcessEntry], before: [pid_t: proc_bsdinfo],
                                         readCurrent: (pid_t) -> proc_bsdinfo? = details) -> [ProcessEntry] {
        let byPID = Dictionary(entries.map { ($0.pid, $0.generation) }, uniquingKeysWith: { first, _ in first })
        let parentPIDs = Set(entries.compactMap { entry -> pid_t? in
            if case .unverified = entry.parentObservation { return nil }
            return entry.parentPID
        })
        var verified: [pid_t: ProcessGeneration] = [:]
        for pid in parentPIDs {
            guard let generation = byPID[pid], before[pid].map(ProcessGeneration.init) == generation,
                  readCurrent(pid).map(ProcessGeneration.init) == generation else { continue }
            verified[pid] = generation
        }
        return entries.map { entry in
            if case .unverified = entry.parentObservation { return entry }
            var observed = entry
            observed.parentObservation = verified[entry.parentPID].map(ProcessParentObservation.verified) ?? .unverified
            return observed
        }
    }

    static func observedPorts(_ ports: [pid_t: [String]], before: proc_bsdinfo?, after: proc_bsdinfo) -> [String] {
        let generation = ProcessGeneration(after)
        guard let values = ports[generation.pid], before.map(ProcessGeneration.init) == generation else { return [] }
        return values
    }

    /// Captures group members and descendants only while the task leader matches its stored birth.
    /// An empty result means the leader could not be verified throughout the scan.
    static func taskTree(leader: pid_t, startedSeconds: UInt64, startedMicroseconds: UInt64) -> [ProcessEntry] {
        guard leader > 1, leader != getpid(), startedSeconds > 0 else { return [] }
        let uid = getuid()
        func isLeader(_ info: proc_bsdinfo) -> Bool {
            info.pbi_uid == uid && info.pbi_start_tvsec == startedSeconds &&
                info.pbi_start_tvusec == startedMicroseconds && info.pbi_status != UInt32(SZOMB)
        }
        guard let before = details(leader), isLeader(before) else { return [] }
        let pids = processIDs()
        let initial = sampleBSD(pids)
        var captured: [ProcessEntry] = []
        var hasLeader = false
        for pid in pids where pid > 1 {
            guard let info = details(pid) else { continue }
            if pid == leader {
                guard isLeader(info) else { return [] }
                hasLeader = true
            }
            captured.append(ProcessEntry(pid: pid, name: "", owner: "", uid: info.pbi_uid,
                                         startedSeconds: info.pbi_start_tvsec, startedMicroseconds: info.pbi_start_tvusec,
                                         parentPID: pid_t(info.pbi_ppid), processGroup: pid_t(info.pbi_pgid),
                                         parentObservation: parentEvidence(in: info, comparedTo: initial[pid])))
        }
        let observations = verifyParentObservations(captured, before: initial)
        guard hasLeader, let after = details(leader), isLeader(after) else { return [] }

        let entries = Dictionary(observations.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        let children = ProcessAncestry(entries).children
        var tree = entries.values.filter { $0.processGroup == leader || $0.pid == leader }
        var seen = Set(tree.map(\.pid))
        var index = 0
        while index < tree.count {
            let parent = tree[index].pid
            index += 1
            for child in children[parent] ?? [] where seen.insert(child).inserted { tree.append(entries[child]!) }
        }
        return tree
    }

    static func snapshot() -> [ProcessEntry] { capture(includeDetails: true) }

    static func attributionEntries() -> [ProcessEntry] { capture(includeDetails: false) }

    private static func capture(includeDetails: Bool) -> [ProcessEntry] {
        let uid = getuid()
        let initial = sampleBSD(processIDs())
        let ports = listeningPorts()
        let pids = processIDs()
        guard !pids.isEmpty else { return [] }
        var owners: [uid_t: String] = [:]
        var argumentBuffer = [UInt8](repeating: 0, count: argumentBufferCapacity())
        var markerCandidates: [pid_t: [AgentMarker]] = [:]
        let entries = pids.compactMap { pid -> ProcessEntry? in
            guard pid > 0 else { return nil }
            let info: proc_bsdinfo
            var residentBytes: UInt64?
            var combined = proc_taskallinfo()
            let combinedSize = Int32(MemoryLayout<proc_taskallinfo>.size)
            if includeDetails, proc_pidinfo(pid, PROC_PIDTASKALLINFO, 0, &combined, combinedSize) == combinedSize {
                info = combined.pbsd
                residentBytes = combined.ptinfo.pti_resident_size
            } else {
                let sampled = includeDetails ? details(pid) : initial[pid] ?? details(pid)
                guard let bsd = sampled, includeDetails || bsd.pbi_uid == uid else { return nil }
                info = bsd
                if includeDetails {
                    var task = proc_taskinfo()
                    let taskSize = Int32(MemoryLayout<proc_taskinfo>.size)
                    if proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &task, taskSize) == taskSize {
                        residentBytes = task.pti_resident_size
                    }
                }
            }
            let arguments = info.pbi_uid == uid ? processArguments(pid, buffer: &argumentBuffer) : .empty
            let directory = includeDetails ? workingDirectory(pid) : ""
            guard var current = details(pid), ProcessGeneration(current) == ProcessGeneration(info) else { return nil }
            let name = withUnsafePointer(to: &current.pbi_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: 32) { String(cString: $0) }
            }
            let fallback = withUnsafePointer(to: &current.pbi_comm) {
                $0.withMemoryRebound(to: CChar.self, capacity: 16) { String(cString: $0) }
            }
            if !arguments.markers.isEmpty { markerCandidates[pid] = arguments.markers }
            let owner: String
            if includeDetails {
                if owners[info.pbi_uid] == nil {
                    owners[info.pbi_uid] = getpwuid(info.pbi_uid).map { String(cString: $0.pointee.pw_name) } ?? String(info.pbi_uid)
                }
                owner = owners[info.pbi_uid]!
            } else { owner = "" }
            return ProcessEntry(pid: pid, name: name.isEmpty ? fallback : name, owner: owner, uid: info.pbi_uid,
                                startedSeconds: info.pbi_start_tvsec, startedMicroseconds: info.pbi_start_tvusec,
                                parentPID: pid_t(current.pbi_ppid), processGroup: pid_t(current.pbi_pgid),
                                residentBytes: residentBytes, command: arguments.command,
                                listeningPorts: observedPorts(ports, before: initial[pid], after: current),
                                workingDirectory: directory, agentMarker: arguments.marker,
                                backgroundTaskRun: arguments.taskRun, argv: arguments.argv,
                                parentObservation: parentEvidence(in: current, comparedTo: initial[pid]))
        }
        let observed = verifyParentObservations(entries, before: initial)
        let resolved = resolvingMarkers(observed, candidates: markerCandidates)
        guard includeDetails else { return resolved }
        return resolved.sorted {
            let comparison = $0.name.localizedCaseInsensitiveCompare($1.name)
            return comparison == .orderedSame ? $0.pid < $1.pid : comparison == .orderedAscending
        }
    }

    /// Nested agents can inherit another agent's markers. Prefer the nearest live agent's kind;
    /// without ancestry, a Codex thread identifier takes priority over a general session identifier.
    static func resolvingMarkers(_ entries: [ProcessEntry], candidates: [pid_t: [AgentMarker]]) -> [ProcessEntry] {
        let mixedKinds = candidates.compactMapValues { markers -> Set<AgentKind>? in
            let kinds = Set(markers.map(\.kind))
            return kinds.count > 1 ? kinds : nil
        }
        guard !mixedKinds.isEmpty else { return entries }
        let byPID = Dictionary(entries.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        let ancestry = ProcessAncestry(byPID, includeSystemRoot: true)
        let agents = byPID.compactMapValues { entry in
            Attribution.isAgentHelper(entry) ? nil : Attribution.agentKind(entry)
        }
        var nearest: [Set<AgentKind>: [pid_t: AgentKind]] = [:]
        for kinds in Set(mixedKinds.values) {
            nearest[kinds] = ancestry.nearest(agents.filter { kinds.contains($0.value) })
        }
        return entries.map { entry in
            guard let kinds = mixedKinds[entry.pid], let kind = nearest[kinds]?[entry.pid],
                  let marker = candidates[entry.pid]?.first(where: { $0.kind == kind }) else { return entry }
            var resolved = entry
            resolved.agentMarker = marker
            return resolved
        }
    }

    static func workingDirectory(_ pid: pid_t) -> String {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return "" }
        return withUnsafePointer(to: &info.pvi_cdir.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
    }

    /// Most processes fit in the starting buffer and need only one PROCARGS2 call.
    static func argumentBufferCapacity() -> Int { argumentMaximum }

    private static let argumentMaximum: Int = {
        var maximum: Int32 = 0
        var size = MemoryLayout<Int32>.size
        var mib: [Int32] = [CTL_KERN, KERN_ARGMAX]
        guard sysctl(&mib, 2, &maximum, &size, nil, 0) == 0, maximum > 0 else { return 262_144 }
        return Int(maximum)
    }()

    static func commandLine(_ pid: pid_t) -> String {
        guard details(pid)?.pbi_uid == getuid() else { return "" }
        return processArguments(pid, capacity: argumentBufferCapacity()).command
    }

    struct Arguments {
        let argv: [String]
        let markers: [AgentMarker]
        /// PROCESSES_TASK_RUN: set on processes started by a background task of this app.
        var taskRun: String? = nil
        var marker: AgentMarker? { markers.first }
        static let empty = Arguments(argv: [], markers: [])

        var command: String {
            argv.map { word in
                guard word.isEmpty || word.contains(where: { $0.isWhitespace || $0 == "\"" || $0 == "'" || $0 == "\\" })
                else { return word }
                let escaped = word.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                return "\"\(escaped)\""
            }.joined(separator: " ")
        }
    }

    static func processArguments(_ pid: pid_t, capacity: Int) -> Arguments {
        let limit = argumentMaximum + MemoryLayout<Int32>.size
        var bytes = [UInt8](repeating: 0, count: min(limit, max(0, capacity)))
        return processArguments(pid, buffer: &bytes)
    }

    static func processArguments(_ pid: pid_t, buffer bytes: inout [UInt8]) -> Arguments {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        let headerSize = MemoryLayout<Int32>.size
        // Darwin caps the argument area at ARG_MAX, excluding the leading argc.
        let limit = argumentMaximum + headerSize
        let capacity = min(bytes.count, limit)
        if capacity > headerSize {
            var size = capacity
            let status = bytes.withUnsafeMutableBytes { sysctl(&mib, 3, $0.baseAddress, &size, nil, 0) }
            if status == 0 && size < capacity { return parseArguments(bytes.prefix(size)) }
            guard status == 0 || errno == ENOMEM else { return .empty }
        }

        // A successful reply at capacity can be shifted: the kernel copied the tail of the stack.
        var needed = 0
        guard sysctl(&mib, 3, nil, &needed, nil, 0) == 0, needed > headerSize, needed <= limit else { return .empty }
        let retryCapacity = min(limit, max(capacity + 1, needed + 1))
        guard retryCapacity > capacity else { return .empty }
        if bytes.count < retryCapacity { bytes = [UInt8](repeating: 0, count: retryCapacity) }
        var size = retryCapacity
        let status = bytes.withUnsafeMutableBytes { sysctl(&mib, 3, $0.baseAddress, &size, nil, 0) }
        guard status == 0, size < retryCapacity else { return .empty }
        return parseArguments(bytes.prefix(size))
    }

    // CLAUDECODE is only a boolean, so it cannot supply a stable session identity by itself.
    private static let environmentKeys: [(bytes: [UInt8], kind: AgentKind)] = [
        (Array("CODEX_THREAD_ID=".utf8), .codex),
        (Array("CLAUDE_CODE_SESSION_ID=".utf8), .claude),
        (Array("CODEX_SESSION_ID=".utf8), .codex)
    ]

    // This whitelisted value is never decoded: retain only the numeric socket basename.
    private static let messagingSocketKey = Array("CLAUDE_CODE_MESSAGING_SOCKET=".utf8)
    private static let taskRunKey = Array("PROCESSES_TASK_RUN=".utf8)

    private static func messagingHostPID(_ value: UnsafeRawBufferPointer) -> pid_t? {
        let suffix = Array(".sock".utf8)
        guard value.count > suffix.count,
              suffix.enumerated().allSatisfy({ value[value.count - suffix.count + $0.offset] == $0.element }) else { return nil }
        let end = value.count - suffix.count
        var start = end
        while start > 0 && value[start - 1] != 47 { start -= 1 } // last '/' byte
        guard start < end else { return nil }
        var pid: pid_t = 0
        for index in start..<end {
            let byte = value[index]
            guard byte >= 48 && byte <= 57 else { return nil }
            let digit = pid_t(byte - 48)
            guard pid <= (pid_t.max - digit) / 10 else { return nil }
            pid = pid * 10 + digit
        }
        return pid > 1 ? pid : nil
    }

    /// Never decode an environment entry before checking its key as bytes.
    /// C scans keep this cheap even in an unoptimized app with large inherited environments.
    static func parseArguments(_ bytes: ArraySlice<UInt8>) -> Arguments {
        bytes.withUnsafeBytes { buffer in
            guard buffer.count > MemoryLayout<Int32>.size, let base = buffer.baseAddress else {
                return .empty
            }
            let argc = buffer.loadUnaligned(as: Int32.self)
            guard argc > 0, argc < buffer.count else { return .empty }
            func endOfString(_ start: Int) -> Int {
                guard start < buffer.count,
                      let end = memchr(base.advanced(by: start), 0, buffer.count - start) else { return buffer.count }
                return base.distance(to: UnsafeRawPointer(end))
            }
            func decode(_ start: Int, _ end: Int) -> String {
                String(decoding: UnsafeBufferPointer(start: base.advanced(by: start).assumingMemoryBound(to: UInt8.self),
                                                     count: end - start), as: UTF8.self)
            }
            let pathStart = MemoryLayout<Int32>.size
            let pathEnd = endOfString(pathStart)
            guard pathEnd > pathStart, pathEnd < buffer.count else { return .empty }
            // exec aligns the saved path field to the target's pointer size. PROCARGS2 strips
            // its executable_path= prefix; it is 16 bytes, so 64-bit alignment stays the same.
            let alignment = MemoryLayout<UInt>.size
            let pathLength = pathEnd - pathStart + 1
            let padding = (alignment - pathLength % alignment) % alignment
            var offset = pathEnd + 1 + padding
            guard offset <= buffer.count, (pathEnd + 1..<offset).allSatisfy({ buffer[$0] == 0 }) else { return .empty }
            var arguments: [String] = []
            for index in 0..<argc {
                let end = endOfString(offset)
                guard end < buffer.count else { return .empty }
                // An empty argv[0] still consumes one argument. Use the saved executable name for display.
                let argument = index == 0 && end == offset ? decode(pathStart, pathEnd) : decode(offset, end)
                arguments.append(argument)
                offset = end + 1
            }
            var markers: [Int: AgentMarker] = [:]
            var messagingHost: pid_t?
            var taskRun: String?
            while offset < buffer.count {
                let end = endOfString(offset)
                guard end < buffer.count else { return .empty }
                if end == offset { break } // environment terminator, before Apple's trailing strings
                for (priority, key) in environmentKeys.enumerated() where end - offset > key.bytes.count {
                    let matches = key.bytes.withUnsafeBytes { expected in
                        memcmp(base.advanced(by: offset), expected.baseAddress!, key.bytes.count) == 0
                    }
                    if matches {
                        markers[priority] = AgentMarker(kind: key.kind, sessionID: decode(offset + key.bytes.count, end))
                    }
                }
                if end - offset > messagingSocketKey.count {
                    let matches = messagingSocketKey.withUnsafeBytes { expected in
                        memcmp(base.advanced(by: offset), expected.baseAddress!, messagingSocketKey.count) == 0
                    }
                    if matches {
                        messagingHost = messagingHostPID(UnsafeRawBufferPointer(start: base.advanced(by: offset + messagingSocketKey.count),
                                                                             count: end - offset - messagingSocketKey.count))
                    }
                }
                if end - offset > taskRunKey.count {
                    let matches = taskRunKey.withUnsafeBytes { expected in
                        memcmp(base.advanced(by: offset), expected.baseAddress!, taskRunKey.count) == 0
                    }
                    if matches { taskRun = String(decode(offset + taskRunKey.count, end).prefix(128)) }
                }
                offset = end + 1
            }
            let ordered = markers.keys.sorted().compactMap { key -> AgentMarker? in
                guard var marker = markers[key] else { return nil }
                if marker.kind == .claude { marker.hostPID = messagingHost }
                return marker
            }
            return Arguments(argv: arguments, markers: ordered, taskRun: taskRun)
        }
    }

    static func listeningPorts() -> [pid_t: [String]] {
        listeningPorts(executable: "/usr/sbin/lsof", arguments: ["-nP", "-a", "-iTCP", "-sTCP:LISTEN", "-Fpn"],
                       timeout: .seconds(2))
    }

    static func listeningPorts(executable: String, arguments: [String], timeout: Duration) -> [pid_t: [String]] {
        var output: [Int32] = [-1, -1]
        guard pipe(&output) == 0 else { return [:] }
        let readFD = output[0]
        var writeFD = output[1]
        defer {
            close(readFD)
            if writeFD >= 0 { close(writeFD) }
        }
        guard fcntl(readFD, F_SETFD, FD_CLOEXEC) == 0, fcntl(writeFD, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(readFD, F_SETFL, O_NONBLOCK) == 0 else { return [:] }

        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return [:] }
        defer { posix_spawn_file_actions_destroy(&actions) }
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { return [:] }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawn_file_actions_adddup2(&actions, writeFD, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0 else { return [:] }

        let argv = ([executable] + arguments).map { strdup($0) }
        defer { argv.forEach { free($0) } }
        guard !argv.contains(nil) else { return [:] }
        var pid: pid_t = 0
        guard posix_spawn(&pid, executable, &actions, &attributes, argv + [nil], _NSGetEnviron().pointee) == 0 else { return [:] }
        close(writeFD)
        writeFD = -1

        var ownsChild = true
        defer {
            if ownsChild {
                // Our child stays unreaped until after signaling, so its PID cannot be recycled.
                let child = pid
                kill(child, SIGKILL)
                // Never make the caller wait for a stuck kernel operation to finish after SIGKILL.
                DispatchQueue.global(qos: .utility).async {
                    while waitpid(child, nil, 0) < 0 && errno == EINTR {}
                }
            }
        }

        let deadline = ContinuousClock.now.advanced(by: timeout)
        var descriptor = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while ContinuousClock.now < deadline {
            if descriptor.fd < 0 {
                let result = waitpid(pid, nil, WNOHANG)
                if result == pid {
                    ownsChild = false
                    return parseListeningPorts(String(decoding: data, as: UTF8.self))
                }
                if result < 0 && errno != EINTR {
                    if errno == ECHILD { ownsChild = false }
                    return [:]
                }
                // EOF can arrive before the child exits; keep the same deadline.
                usleep(1_000)
                continue
            }
            let remaining = ContinuousClock.now.duration(to: deadline).components
            let milliseconds = Double(remaining.seconds) * 1_000 + Double(remaining.attoseconds) / 1e15
            let ready = poll(&descriptor, 1, Int32(max(1, min(100, milliseconds.rounded(.up)))))
            if ready < 0 && errno != EINTR { return [:] }
            guard ready > 0 else { continue }
            let count = buffer.withUnsafeMutableBytes { Darwin.read(readFD, $0.baseAddress, $0.count) }
            if count > 0 { data.append(contentsOf: buffer.prefix(count)) }
            else if count == 0 { descriptor.fd = -1 }
            else if errno != EAGAIN && errno != EINTR { return [:] }
        }
        return [:]
    }

    static func parseListeningPorts(_ output: String) -> [pid_t: [String]] {
        var result: [pid_t: [String]] = [:]
        var pid: pid_t?
        for line in output.split(separator: "\n") {
            if line.first == "p" { pid = pid_t(line.dropFirst()) }
            if line.first == "n", let pid, let port = line.split(separator: ":").last,
               UInt16(port) != nil {
                let value = String(port)
                if !(result[pid] ?? []).contains(value) { result[pid, default: []].append(value) }
            }
        }
        return result.mapValues { $0.sorted { (Int($0) ?? 0) < (Int($1) ?? 0) } }
    }

    private typealias AuditSignal = @convention(c) (UnsafeMutablePointer<audit_token_t>, Int32) -> Int32

    // This libproc entry point is absent on some supported macOS releases.
    private static let signalWithAuditToken: AuditSignal? = {
        guard let handle = dlopen(nil, RTLD_LAZY) else { return nil }
        defer { dlclose(handle) }
        guard let symbol = dlsym(handle, "proc_signal_with_audittoken") else { return nil }
        return unsafeBitCast(symbol, to: AuditSignal.self)
    }()

    private static func auditToken(for pid: pid_t) -> audit_token_t? {
        var task: mach_port_name_t = 0
        guard task_name_for_pid(mach_task_self_, pid, &task) == KERN_SUCCESS, task != 0 else { return nil }
        defer { mach_port_deallocate(mach_task_self_, task) }
        var token = audit_token_t()
        var count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &token) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(task, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? token : nil
    }

    static func isAlive(_ process: ProcessEntry) -> Bool {
        guard let current = details(process.pid),
              current.pbi_start_tvsec == process.startedSeconds,
              current.pbi_start_tvusec == process.startedMicroseconds,
              current.pbi_uid == process.uid else { return false }
        return current.pbi_status != UInt32(SZOMB)
    }

    static func terminate(_ process: ProcessEntry, force: Bool = false) throws {
        try signal(process, force ? SIGKILL : SIGTERM, allowNumericFallback: true)
    }

    /// Adopted tasks cannot pin the target's lifetime. Require a kernel-checked token for every signal.
    static func signalVerified(_ process: ProcessEntry, _ value: Int32) throws {
        try signal(process, value, allowNumericFallback: false)
    }

    private static func signal(_ process: ProcessEntry, _ signal: Int32, allowNumericFallback: Bool) throws {
        guard process.canTerminate else { throw Failure.forbidden }
        if let signalWithAuditToken, var token = auditToken(for: process.pid) {
            // Acquire the token first, then confirm it still names the birth the caller selected.
            guard isAlive(process) else { throw Failure.gone }
            var error = signalWithAuditToken(&token, signal)
            // An exec can change the kernel token without changing the process birth.
            if error == ESRCH, var refreshed = auditToken(for: process.pid) {
                guard isAlive(process) else { throw Failure.gone }
                error = signalWithAuditToken(&refreshed, signal)
            }
            if error == 0 { return }
            if error != ENOSYS && error != ENOTSUP {
                if error == ESRCH && !isAlive(process) { throw Failure.gone }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(error))
            }
        }
        guard allowNumericFallback else { throw Failure.identitySignalUnavailable }
        // Restricted targets and older systems may offer only a numeric PID. Check it immediately before kill.
        // If the PID is recycled between the check and the syscall, the replacement can still receive the signal.
        guard isAlive(process) else { throw Failure.gone }
        guard Darwin.kill(process.pid, signal) == 0 else {
            let error = errno
            if error == ESRCH { throw Failure.gone }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(error))
        }
    }

    enum Failure: LocalizedError {
        case forbidden, gone, identitySignalUnavailable
        var errorDescription: String? {
            switch self {
            case .forbidden: "This process cannot be stopped from the app."
            case .gone: "The process has already exited or been replaced. Refresh the list."
            case .identitySignalUnavailable: "macOS did not provide identity-bound signaling for this process."
            }
        }
    }
}

private extension ProcessGeneration {
    init(_ info: proc_bsdinfo) {
        self.init(pid: pid_t(info.pbi_pid), uid: info.pbi_uid, seconds: info.pbi_start_tvsec,
                  microseconds: info.pbi_start_tvusec)
    }
}

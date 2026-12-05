import Foundation
import Darwin
import Testing
@testable import ProcessesMenu

// Integration checks against this test process and harmless children (/bin/sleep, /bin/sh, the compiled fixture).
// Main actor: Foundation's Process.waitUntilExit() observes termination through the launching thread's run loop,
// so launching and waiting must stay on one thread (a cooperative-pool test can resume elsewhere after an await and hang).
@Suite(.serialized) @MainActor
struct ProcessServiceChecks {
    /// RSS, parent PID, PGID, command, cwd, TCP listener, whitelist parser, self/stale identity protection, TERM/KILL of a child
    @Test func ownSnapshotListenerAndChildSignals() throws {
        let snapshot = ProcessService.snapshot()
        let own = try #require(snapshot.first(where: { $0.pid == getpid() }), "Current process missing from snapshot")
        #expect(!own.name.isEmpty && !own.canTerminate)
        #expect((own.residentBytes ?? 0) > 0)
        #expect(own.parentPID == getppid())
        #expect(own.processGroup == getpgrp())
        #expect(!own.command.isEmpty)
        #expect(own.argv == CommandLine.arguments)
        #expect(own.workingDirectory == FileManager.default.currentDirectoryPath)
        expectFailure { try ProcessService.terminate(own) }

        let attributionEntries = ProcessService.attributionEntries()
        let compactOwn = attributionEntries.first { $0.pid == own.pid }
        #expect(compactOwn?.command == own.command && compactOwn?.argv == own.argv && compactOwn?.parentPID == own.parentPID)
        #expect(attributionEntries.allSatisfy {
            $0.uid == getuid() && $0.residentBytes == nil && $0.workingDirectory.isEmpty && $0.owner.isEmpty
        })

        let parsed = ProcessService.parseListeningPorts("p42\nn127.0.0.1:3000\nn[::1]:3000\nn*:8080\np43\nn*:9000\n")
        #expect(parsed[42] == ["3000", "8080"] && parsed[43] == ["9000"])
        let server = socket(AF_INET, SOCK_STREAM, 0)
        #expect(server >= 0)
        defer { close(server) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(server, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        #expect(bound == 0 && listen(server, 1) == 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let found = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(server, $0, &length) }
        }
        #expect(found == 0)
        let port = String(UInt16(bigEndian: address.sin_port))
        #expect(ProcessService.listeningPorts()[getpid()]?.contains(port) == true)

        for force in [false, true] {
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/bin/sleep")
            child.arguments = ["30"]
            try child.run()
            defer { if child.isRunning { child.terminate() }; child.waitUntilExit() }
            let entry = try #require(ProcessService.snapshot().first(where: { $0.pid == child.processIdentifier }),
                                     "Child process missing from snapshot")
            let stale = ProcessEntry(pid: entry.pid, name: entry.name, owner: entry.owner, uid: entry.uid,
                                     startedSeconds: entry.startedSeconds + 1, startedMicroseconds: entry.startedMicroseconds)
            expectFailure { try ProcessService.terminate(stale, force: force) }
            #expect(child.isRunning)
            try ProcessService.terminate(entry, force: force)
            child.waitUntilExit()
            #expect(child.terminationReason == .uncaughtSignal)
            #expect(child.terminationStatus == (force ? SIGKILL : SIGTERM))
        }
    }

    /// equal generations preserve lsof ports and parent links across clock rollback, while reused generations are rejected
    @Test func captureIdentityAcrossClockCorrection() {
        let owner = getuid()
        let parent = ProcessEntry(pid: 159_000, name: "node", owner: "synthetic", uid: owner, startedSeconds: 9_000,
                                  startedMicroseconds: 10, listeningPorts: ["8080"])
        let child = ProcessEntry(pid: 159_001, name: "worker", owner: "synthetic", uid: owner, startedSeconds: 8_000,
                                 startedMicroseconds: 20, parentPID: parent.pid)
        func info(_ entry: ProcessEntry) -> proc_bsdinfo {
            var value = proc_bsdinfo()
            value.pbi_pid = UInt32(entry.pid)
            value.pbi_uid = entry.uid
            value.pbi_start_tvsec = entry.startedSeconds
            value.pbi_start_tvusec = entry.startedMicroseconds
            return value
        }
        let stable = info(parent)
        var recycled = stable
        recycled.pbi_start_tvusec += 1
        let ports = [parent.pid: ["8080"]]
        // The previously started server's wall-clock birth can be ahead of the clock during lsof.
        #expect(ProcessService.observedPorts(ports, before: stable, after: stable) == ["8080"])
        #expect(ProcessService.observedPorts(ports, before: recycled, after: stable).isEmpty)
        #expect(ProcessService.observedPorts(ports, before: nil, after: stable).isEmpty)
        let entries = [parent, child]
        func observed(before: proc_bsdinfo, after: proc_bsdinfo) -> [ProcessEntry] {
            ProcessService.verifyParentObservations(entries, before: [parent.pid: before]) {
                $0 == parent.pid ? after : nil
            }
        }
        let matched = observed(before: stable, after: stable)
        #expect(Attribution.grouped(matched).map { $0.tree.map(\.pid) } == [[parent.pid, child.pid]])
        #expect(ProcessService.stopOrder(matched).map(\.pid) == [child.pid, parent.pid])
        for (before, after) in [(recycled, stable), (stable, recycled)] {
            let mismatched = observed(before: before, after: after)
            #expect(Attribution.grouped(mismatched).map(\.id) == [parent.pid, child.pid])
        }
        var ordinary = info(child)
        ordinary.pbi_ppid = UInt32(parent.pid)
        var traced = ordinary
        traced.pbi_flags = UInt32(PROC_FLAG_TRACED)
        var changedParent = ordinary
        changedParent.pbi_ppid = 1
        func withChildSamples(_ earlier: proc_bsdinfo?, _ current: proc_bsdinfo) -> [ProcessEntry] {
            var tracee = child
            tracee.parentObservation = ProcessService.parentEvidence(in: current, comparedTo: earlier)
            return ProcessService.verifyParentObservations([parent, tracee], before: [parent.pid: stable]) {
                $0 == parent.pid ? stable : nil
            }
        }
        for (earlier, current) in [(ordinary, traced), (traced, ordinary), (changedParent, ordinary)] {
            let uncertain = withChildSamples(earlier, current)
            #expect(uncertain[1].parentPID == parent.pid, "the displayed PPID remains available")
            #expect(Attribution.grouped(uncertain).map(\.id) == [parent.pid, child.pid],
                         "a traced or changing PPID cannot establish ownership")
        }
        let ordinaryEntries = withChildSamples(ordinary, ordinary)
        #expect(Attribution.grouped(ordinaryEntries).map { $0.tree.map(\.pid) } == [[parent.pid, child.pid]],
                     "an ordinary verified parent relationship still works across clock rollback")
        // The same verified child observation cannot be paired with a replacement in a later input.
        let replacement = ProcessEntry(pid: parent.pid, name: parent.name, owner: parent.owner, uid: owner,
                                       startedSeconds: 7_000, startedMicroseconds: 10, listeningPorts: ["8081"])
        #expect(Attribution.grouped([replacement, matched[1]]).map(\.id) == [parent.pid, child.pid])
    }

    /// child-first stop order for a 6,000-process chain, PID ties, cycles and invalid birth edges
    @Test func stopOrder() {
        let root: pid_t = 160_000
        func node(_ pid: pid_t, parent: pid_t, microseconds: UInt64 = 1) -> ProcessEntry {
            ProcessEntry(pid: pid, name: "fixture", owner: "synthetic", uid: getuid(), startedSeconds: 1,
                         startedMicroseconds: microseconds, parentPID: parent)
        }
        let chain = (root..<(root + 6_000)).map { node($0, parent: $0 - 1) }
        #expect(ProcessService.stopOrder(chain).map(\.pid) == Array(chain.reversed().map(\.pid)))
        let cycle = [node(10, parent: 11), node(11, parent: 12), node(12, parent: 10),
                     node(13, parent: 10), node(14, parent: 0), node(9, parent: 13)]
        #expect(ProcessService.stopOrder(cycle + [cycle[0]]).map(\.pid) == [9, 13, 12, 11, 10, 14])
        let invalidEdge = [node(14, parent: 0, microseconds: 2), node(13, parent: 14)]
        #expect(ProcessService.stopOrder(invalidEdge).map(\.pid) == [14, 13])
    }

    /// an exited, unreaped child is rejected by the signal API
    @Test func exitedIdentity() throws {
        let executable = "/bin/sh"
        let argv = ([executable, "-c", "kill -STOP $$"] as [String]).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var child: pid_t = 0
        try #require(posix_spawn(&child, executable, nil, nil, argv, [nil]) == 0)
        var status: Int32 = 0
        var waited: pid_t
        repeat { waited = waitpid(child, &status, WUNTRACED) } while waited < 0 && errno == EINTR
        try #require(waited == child)
        let info = try #require(ProcessService.details(child))
        let entry = ProcessEntry(pid: child, name: "sh", owner: "synthetic", uid: info.pbi_uid,
                                 startedSeconds: info.pbi_start_tvsec, startedMicroseconds: info.pbi_start_tvusec)
        defer {
            kill(child, SIGKILL)
            while waitpid(child, nil, 0) < 0 && errno == EINTR {}
        }
        try ProcessService.terminate(entry, force: true)
        var exited = siginfo_t()
        var result: Int32
        repeat { result = waitid(P_PID, id_t(child), &exited, WEXITED | WNOWAIT) } while result != 0 && errno == EINTR
        #expect(result == 0 && exited.si_status == SIGKILL)
        do {
            try ProcessService.terminate(entry)
            Issue.record("An exited birth cannot be signaled")
        } catch ProcessService.Failure.gone {}
    }

    /// port probe timeout drops partial output and kills and reaps the child, with or without early EOF
    @Test func portProbeDeadline() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = try ProcessFixture.path()
        for mode in ["open", "closed"] {
            let pidFile = directory.appendingPathComponent(mode)
            let start = ContinuousClock.now
            let ports = ProcessService.listeningPorts(executable: fixture,
                arguments: ["--port-probe-child", pidFile.path, mode], timeout: .milliseconds(1500))
            // Under a loaded full run the child needs time to write its PID file before the deadline kills it.
            #expect(ports.isEmpty && start.duration(to: .now) < .seconds(3))
            let pid = try #require(pid_t(try String(contentsOf: pidFile, encoding: .utf8)))
            let cleanupDeadline = ContinuousClock.now.advanced(by: .seconds(2))
            while kill(pid, 0) == 0 && ContinuousClock.now < cleanupDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            let probe = kill(pid, 0)
            let probeError = errno
            #expect(probe == -1 && probeError == ESRCH)
        }
    }

    /// inherited markers (whitelisted environment only), stale/foreign/init identities are never signalled
    @Test func markersAndIdentityProtectedStop() async throws {
        // A synthetic byte buffer proves that only the whitelist's values reach the result.
        let parsed = parseFixture(2, contents: "/bin/sleep\060\0UNRELATED_SECRET=not-an-argument\0CODEX_SESSION_ID=fallback\0CODEX_THREAD_ID=preferred\0\0")
        #expect(parsed.command == "/bin/sleep 60")
        #expect(parsed.marker == AgentMarker(kind: .codex, sessionID: "preferred"))
        let claude = parseFixture(1, contents: "/bin/sleep\0CLAUDECODE=1\0CLAUDE_CODE_SESSION_ID=synthetic\0UNRELATED_SECRET=ignored\0")
        #expect(claude.marker == AgentMarker(kind: .claude, sessionID: "synthetic"))

        let markerChild = Process()
        markerChild.executableURL = URL(fileURLWithPath: "/bin/sleep")
        markerChild.arguments = ["60"]
        let marker = AgentMarker(kind: .codex, sessionID: "test-" + UUID().uuidString)
        // Supply a minimal environment instead of copying the test runner's environment.
        markerChild.environment = ["CODEX_THREAD_ID": marker.sessionID, "UNRELATED_SECRET": "synthetic"]
        try markerChild.run()
        let marked = try #require(ProcessService.snapshot().first { $0.pid == markerChild.processIdentifier })
        defer { try? ProcessService.terminate(marked, force: true); markerChild.waitUntilExit() }
        if marked.agentMarker == nil {
            print("SKIP: /bin/sleep environment is omitted by KERN_PROCARGS2 on this host; the compiled fixture covers marker parsing")
        } else { #expect(marked.agentMarker == marker) }
        #expect(marked.processGroup == getpgid(marked.pid))
        let markerStop = await ProcessService.stop([marked], grace: 1)
        #expect(markerStop.stopped == [marked.pid] && markerStop.killed.isEmpty && markerStop.failed.isEmpty)
        markerChild.waitUntilExit()

        let unrestricted = Process()
        unrestricted.executableURL = URL(fileURLWithPath: try ProcessFixture.path())
        unrestricted.arguments = ["--marker-child"]
        unrestricted.environment = ["CODEX_THREAD_ID": marker.sessionID, "UNRELATED_SECRET": "synthetic",
                                    "CLAUDE_CODE_SESSION_ID": "synthetic-host-child",
                                    "CLAUDE_CODE_MESSAGING_SOCKET": "/tmp/synthetic/\(getpid()).sock"]
        try unrestricted.run()
        let unrestrictedEntry = try #require(ProcessService.snapshot().first { $0.pid == unrestricted.processIdentifier })
        defer { try? ProcessService.terminate(unrestrictedEntry, force: true); unrestricted.waitUntilExit() }
        // Both kinds are present; resolution prefers the nearest live agent among the test runner's ancestors
        // (Codex when run by a Codex worker, Claude when run inside Claude Code), else the Codex thread ID.
        let expectedClaude = AgentMarker(kind: .claude, sessionID: "synthetic-host-child", hostPID: getpid())
        #expect(unrestrictedEntry.agentMarker == marker || unrestrictedEntry.agentMarker == expectedClaude)
        let inherited = ProcessService.processArguments(unrestrictedEntry.pid, capacity: ProcessService.argumentBufferCapacity())
        #expect(inherited.markers.first { $0.kind == .claude }?.hostPID == getpid())
        let retried = ProcessService.processArguments(unrestrictedEntry.pid, capacity: 36)
        #expect(retried.command == inherited.command && retried.markers == inherited.markers)
        let staleChild = ProcessEntry(pid: unrestrictedEntry.pid, name: "stale", owner: "synthetic", uid: getuid(),
                                      startedSeconds: unrestrictedEntry.startedSeconds + 1, startedMicroseconds: 0)
        let staleStop = await ProcessService.stop([staleChild], grace: 0)
        #expect(staleStop.killed.isEmpty && staleStop.failed.isEmpty && unrestricted.isRunning)
        let foreign = ProcessEntry(pid: unrestrictedEntry.pid, name: "foreign", owner: "synthetic", uid: getuid() + 1,
                                   startedSeconds: unrestrictedEntry.startedSeconds, startedMicroseconds: unrestrictedEntry.startedMicroseconds)
        let initProcess = ProcessEntry(pid: 1, name: "launchd", owner: "synthetic", uid: getuid(),
                                       startedSeconds: 0, startedMicroseconds: 0)
        let forbidden = await ProcessService.stop([foreign, initProcess], grace: 0)
        #expect(forbidden.failed.count == 2 && forbidden.stopped.isEmpty && forbidden.killed.isEmpty && unrestricted.isRunning)
        let unrestrictedResult = await ProcessService.stop([unrestrictedEntry], grace: 1)
        #expect(unrestrictedResult.failed.isEmpty && unrestrictedResult.stopped == [unrestrictedEntry.pid])
        unrestricted.waitUntilExit()
    }

    /// verified task tree rejects stale and exited leader identities
    @Test func verifiedTaskTree() async throws {
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "sleep 60 & first=$!; sleep 60 & second=$!; printf '%s %s\\n' \"$first\" \"$second\"; wait"]
        let output = Pipe()
        shell.standardOutput = output
        try shell.run()
        let line = output.fileHandleForReading.availableData
        let childPIDs = String(decoding: line, as: UTF8.self).split(whereSeparator: { $0.isWhitespace }).compactMap { pid_t($0) }
        #expect(childPIDs.count == 2)
        let ownPIDs = Set(childPIDs + [shell.processIdentifier])
        let tree = ProcessService.snapshot().filter { ownPIDs.contains($0.pid) }
        defer {
            for entry in tree { try? ProcessService.terminate(entry, force: true) }
            shell.waitUntilExit()
        }
        try #require(childPIDs.count == 2 && tree.count == 3)
        let leader = try #require(tree.first { $0.pid == shell.processIdentifier })
        func capturedTree(seconds: UInt64, microseconds: UInt64) -> [ProcessEntry] {
            ProcessService.taskTree(leader: leader.pid, startedSeconds: seconds, startedMicroseconds: microseconds)
        }
        let captured = capturedTree(seconds: leader.startedSeconds, microseconds: leader.startedMicroseconds)
        #expect(Set(captured.map(\.pid)) == ownPIDs)
        #expect(capturedTree(seconds: leader.startedSeconds + 1, microseconds: leader.startedMicroseconds).isEmpty)
        #expect(capturedTree(seconds: leader.startedSeconds, microseconds: leader.startedMicroseconds + 1).isEmpty)
        // Input order deliberately does not encode the parent tree's depth.
        let result = await ProcessService.stop(tree.sorted { $0.pid < $1.pid }, grace: 1)
        #expect(result.failed.isEmpty && result.killed.isEmpty && Set(result.stopped) == ownPIDs)
        shell.waitUntilExit()
        for entry in tree {
            #expect(ProcessService.details(entry.pid).map { $0.pbi_status == UInt32(SZOMB) } ?? true)
        }
        #expect(capturedTree(seconds: leader.startedSeconds, microseconds: leader.startedMicroseconds).isEmpty)
    }

    /// child-first tree stop with TERM-to-KILL escalation; the test process itself is protected
    @Test func termToKillEscalationAndSelfProtection() async throws {
        let stubborn = Process()
        stubborn.executableURL = URL(fileURLWithPath: "/bin/sh")
        stubborn.arguments = ["-c", "trap '' TERM; printf 'ready\\n'; exec /bin/sleep 60"]
        let ready = Pipe()
        stubborn.standardOutput = ready
        try stubborn.run()
        #expect(!ready.fileHandleForReading.availableData.isEmpty)
        let stubbornEntry = try #require(ProcessService.snapshot().first { $0.pid == stubborn.processIdentifier })
        defer { try? ProcessService.terminate(stubbornEntry, force: true); stubborn.waitUntilExit() }
        let escalated = await ProcessService.stop([stubbornEntry], grace: 0.1)
        #expect(escalated.killed == [stubbornEntry.pid] && escalated.failed.isEmpty)
        stubborn.waitUntilExit()
        #expect(stubborn.terminationStatus == SIGKILL)

        let own = try #require(ProcessService.snapshot().first { $0.pid == getpid() })
        let protected = await ProcessService.stop([own], grace: 0)
        #expect(protected.failed[getpid()] != nil && protected.stopped.isEmpty && protected.killed.isEmpty)
    }

    func parseFixture(_ argc: Int32, path: String = "/bin/sleep", contents: String) -> ProcessService.Arguments {
        var bytes = withUnsafeBytes(of: argc) { Array($0) }
        bytes += path.utf8
        bytes.append(0)
        while (bytes.count - MemoryLayout<Int32>.size) % 8 != 0 { bytes.append(0) }
        bytes += contents.utf8
        return ProcessService.parseArguments(bytes[...])
    }

    /// incomplete PROCARGS2 path, arguments, and environment fail closed
    @Test func incompleteArguments() {
        let unterminatedPath = withUnsafeBytes(of: Int32(1)) { Array($0) } + Array("/bin/sleep".utf8)
        let argv = "/bin/sleep\0"
        for incomplete in [
            ProcessService.parseArguments(unterminatedPath[...]),
            parseFixture(2, contents: argv + "60"),
            parseFixture(2, contents: argv),
            parseFixture(1, contents: argv + "CODEX_THREAD_ID=synthetic"),
            parseFixture(1, contents: argv + "CODEX_THREAD_ID=synthetic\0CLAUDE_CODE_MESSAGING_SOCKET=/tmp/123.sock"),
            parseFixture(1, contents: argv + "PROCESSES_TASK_RUN=task/run")
        ] {
            #expect(incomplete.command.isEmpty && incomplete.markers.isEmpty && incomplete.taskRun == nil)
        }
        let complete = parseFixture(1, contents: argv + "CODEX_THREAD_ID=synthetic\0PROCESSES_TASK_RUN=task/run\0")
        #expect(complete.command == "/bin/sleep" && complete.marker?.sessionID == "synthetic" && complete.taskRun == "task/run")
    }

    /// empty argv[0] uses the saved executable path and keeps environment entries out of the command
    @Test func emptyArgvZero() throws {
        for path in ["/bin/sh", "/bin/sleep", "/tmp/seven-args", "/synthetic path/test"] {
            let parsed = parseFixture(2, path: path, contents: "\0argument\0UNRELATED=fixture\0CODEX_THREAD_ID=synthetic\0")
            let quoted = path.contains(" ") ? "\"\(path)\"" : path
            #expect(parsed.command == quoted + " argument" && parsed.marker?.sessionID == "synthetic")
        }
        let executable = try ProcessFixture.path()
        let argv = [strdup(""), nil]
        let settings = ["UNRELATED=synthetic", "PROCESSES_EMPTY_ARGV_FIXTURE=hold", "CODEX_THREAD_ID=empty-argv-fixture"]
        let environment = settings.map { setting in strdup(setting) } + [nil]
        defer {
            argv.forEach { free($0) }
            environment.forEach { free($0) }
        }
        var child: pid_t = 0
        try #require(posix_spawn(&child, executable, nil, nil, argv, environment) == 0)
        let parsed = ProcessService.processArguments(child, capacity: ProcessService.argumentBufferCapacity())
        kill(child, SIGTERM)
        while waitpid(child, nil, 0) < 0 && errno == EINTR {}
        #expect((Attribution.executable(parsed.command) as NSString).lastPathComponent == (executable as NSString).lastPathComponent)
        #expect(!parsed.command.contains("UNRELATED") && parsed.marker?.sessionID == "empty-argv-fixture")
    }

    /// argv preserves literal executable punctuation and token boundaries for labels and recognition
    @Test func structuredArgv() {
        let paths = ["/fixture/name\"quoted", "/fixture/space and 'quote", "/fixture/back\\slash",
                     "/fixture/with \"quote\" and \\slash/codex"]
        for path in paths {
            let args = [path, "synthetic-position", "", "another argument"]
            let parsed = parseFixture(Int32(args.count), path: path, contents: args.joined(separator: "\0") + "\0\0")
            let process = ProcessEntry(pid: 155_000, name: "fixture", owner: "synthetic", uid: getuid(),
                                       startedSeconds: 1, startedMicroseconds: 0, command: parsed.command, argv: parsed.argv)
            #expect(parsed.argv == args && Attribution.executable(process) == path)
            #expect(process.displayName == (path as NSString).lastPathComponent)
            #expect(parsed.command.contains("synthetic-position \"\" \"another argument\""))
            #expect(Attribution.agentKind(process) == (path.hasSuffix("/codex") ? .codex : nil))
        }
    }

    /// byte-only socket PID extraction, key order, malformed/overflow PID rejection, kind isolation; socket values never decoded
    @Test func messagingSocketParser() {
        func parse(_ environment: [String]) -> ProcessService.Arguments {
            parseFixture(1, contents: "/bin/sleep\0" + environment.joined(separator: "\0") + "\0\0")
        }
        let key = "CLAUDE_CODE_MESSAGING_SOCKET="
        for environment in [
            [key + "/tmp/synthetic-private-prefix/14225.sock", "CLAUDE_CODE_SESSION_ID=synthetic"],
            ["CLAUDE_CODE_SESSION_ID=synthetic", key + "/tmp/synthetic-private-prefix/14225.sock"]
        ] {
            let parsed = parse(environment)
            #expect(parsed.marker == AgentMarker(kind: .claude, sessionID: "synthetic", hostPID: 14_225))
            #expect(parsed.command == "/bin/sleep" && !parsed.command.contains("synthetic-private-prefix"))
        }
        let invalid = ["/tmp/not-numeric.sock", "/tmp/14225.sock.backup", "/tmp/.sock", "/tmp/0.sock", "/tmp/1.sock",
                       "/tmp/-14225.sock", "/tmp/+14225.sock", "/tmp/14225x.sock", "/tmp/2147483648.sock",
                       "/tmp/999999999999999999999999.sock", "/tmp/14225.sock/", "/tmp/ 14225.sock"]
        for value in invalid {
            #expect(parse(["CLAUDE_CODE_SESSION_ID=synthetic", key + value]).marker?.hostPID == nil)
        }
        #expect(parse([key + "/tmp/14225.sock"]).marker == nil)
        let mixed = parse([key + "/tmp/14225.sock", "CODEX_THREAD_ID=codex-synthetic", "CLAUDE_CODE_SESSION_ID=claude-synthetic"])
        #expect(mixed.markers.first { $0.kind == .codex }?.hostPID == nil)
        #expect(mixed.markers.first { $0.kind == .claude }?.hostPID == 14_225)
    }

    func expectFailure(_ operation: () throws -> Void, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(throws: (any Error).self, "Expected operation to fail", sourceLocation: sourceLocation) { try operation() }
    }
}

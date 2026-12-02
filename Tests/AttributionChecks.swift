import Foundation
import Darwin

@main
enum AttributionChecks {
    static let now = Date(timeIntervalSince1970: 10_000)
    static let claude = AgentMarker(kind: .claude, sessionID: "claude-synthetic")
    static let codex = AgentMarker(kind: .codex, sessionID: "codex-synthetic")

    static func entry(_ pid: pid_t, _ name: String, parent: pid_t = 1,
                      command: String = "", marker: AgentMarker? = nil,
                      ports: [String] = [], cwd: String = "/project", started: UInt64 = 1,
                      microseconds: UInt64 = 0) -> ProcessEntry {
        ProcessEntry(pid: pid, name: name, owner: "synthetic", uid: getuid(), startedSeconds: started,
                     startedMicroseconds: microseconds, parentPID: parent, processGroup: 99,
                     command: command.isEmpty ? name : command, listeningPorts: ports,
                     workingDirectory: cwd, agentMarker: marker)
    }

    static func main() throws {
        checkDisplayNames()
        checkNoiseAndApplicationExclusion()
        checkDetachedHosts()
        checkRecentDetachedCodex()
        try checkDetachedRolloutCooldown()
        try checkSessionFileCache()
        try checkCachedRolloutReplacement()
        try checkCodexIndexLifetime()
        try checkArchiveMissBackoff()
        checkDeepAttributionAndGroupOrder()
        checkParentBirths()
        checkBadgeCaptureParity()
        let liveClaude = Attribution.build(from: [
            entry(100, "claude"),
            entry(101, "npm exec", parent: 100, command: "npm exec @playwright/mcp --browser chrome", marker: claude),
            entry(102, "node", parent: 101, command: "node /modules/@playwright/mcp/cli.js", marker: claude)
        ], now: now)
        precondition(liveClaude.liveSessions.count == 1 && liveClaude.leftoverSessions.isEmpty)
        let session = liveClaude.liveSessions[0]
        precondition(session.kind == .claude && session.state == .active && session.agentPID == 100)
        precondition(session.sessionID == claude.sessionID && session.processes.count == 1)
        precondition(session.processes[0].role == .mcp && session.processes[0].tree.count == 2)
        precondition(!session.processes[0].tree.contains { $0.pid == 100 })

        let orphan = Attribution.build(from: [
            entry(200, "npm run dev", marker: codex),
            entry(201, "sh", parent: 200, command: "sh -c vite", marker: codex),
            entry(202, "node", parent: 201, command: "node /project/node_modules/vite/bin/vite.js --port 8000", marker: codex, ports: ["8000"])
        ], now: now)
        precondition(orphan.liveSessions.isEmpty && orphan.leftoverSessions.count == 1)
        let leftover = orphan.leftoverSessions[0]
        precondition(leftover.state == .ended && leftover.agentPID == nil)
        precondition(leftover.processes.count == 1 && leftover.processes[0].entry.pid == 202)
        precondition(leftover.processes[0].role == .server && Set(leftover.processes[0].tree.map(\.pid)) == [200, 201, 202])

        let daemonTree = [
            entry(300, "codex", command: "/home/.codex/packages/app-server-daemon/bin/codex"),
            entry(301, "node", parent: 300, marker: codex, ports: ["8080"])
        ]
        let idle = Attribution.build(from: daemonTree, now: now,
                                     sessionFiles: [codex: .init(modifiedAt: now.addingTimeInterval(-1_200))])
        precondition(idle.liveSessions.isEmpty && idle.leftoverSessions[0].state == .idle(seconds: 1_200))
        let recent = Attribution.build(from: daemonTree, now: now,
                                       sessionFiles: [codex: .init(modifiedAt: now.addingTimeInterval(-30))])
        precondition(recent.liveSessions.count == 1 && recent.leftoverSessions.isEmpty)
        let boundary = Attribution.build(from: daemonTree, now: now,
                                         sessionFiles: [codex: .init(modifiedAt: now.addingTimeInterval(-600.5))])
        precondition(boundary.liveSessions.isEmpty && boundary.leftoverSessions[0].state == .idle(seconds: 600))
        let missingFile = Attribution.build(from: daemonTree, now: now)
        precondition(missingFile.leftoverSessions.isEmpty && missingFile.leftoverCount == 0)
        precondition(missingFile.liveSessions.count == 1 && missingFile.liveSessions[0].state == .active)
        precondition(missingFile.liveSessions[0].processes.map(\.id) == [301])
        let pool = entry(302, "npm exec", parent: 300, command: "npm exec @playwright/mcp --headless")
        let daemonPool = Attribution.build(from: [daemonTree[0], pool], now: now)
        precondition(daemonPool.leftoverSessions.isEmpty && daemonPool.leftoverCount == 0, "Daemon-owned MCP pools are not leftovers")
        precondition(daemonPool.liveSessions.count == 1 && daemonPool.liveSessions[0].state == .host)
        precondition(daemonPool.liveSessions[0].processes.map(\.entry.pid) == [302] && daemonPool.liveSessions[0].processes[0].role == .mcp)
        let mixedDaemon = Attribution.build(from: daemonTree + [pool,
            entry(303, "worker", parent: 302),
            entry(304, "worker", parent: 301)],
            now: now, sessionFiles: [codex: .init(modifiedAt: now.addingTimeInterval(-1_200))])
        precondition(mixedDaemon.liveSessions.count == 1 && mixedDaemon.liveSessions[0].state == .host)
        precondition(Set(mixedDaemon.liveSessions[0].processes.flatMap(\.tree).map(\.pid)) == [302, 303])
        precondition(Set(mixedDaemon.leftoverSessions.flatMap(\.processes).flatMap(\.tree).map(\.pid)) == [301, 304])
        var ambientDaemon = daemonTree[0]
        ambientDaemon.agentMarker = codex
        ambientDaemon.parentPID = 305
        let ambientPool = Attribution.build(from: [entry(305, "codex", marker: codex), ambientDaemon, pool,
            entry(303, "worker", parent: 302)],
            now: now, sessionFiles: [codex: .init(modifiedAt: now.addingTimeInterval(-1_200))])
        precondition(ambientPool.leftoverCount == 0)
        let shared = ambientPool.liveSessions.first { $0.state == .host }
        precondition(shared?.agentPID == ambientDaemon.pid && shared?.sessionID == nil)
        precondition(Set(shared?.processes.flatMap(\.tree).map(\.pid) ?? []) == [302, 303])
        let separateThread = AgentMarker(kind: .codex, sessionID: "separate-thread")
        var inheritedPool = pool
        inheritedPool.agentMarker = codex
        var ownedServer = daemonTree[1]
        ownedServer.agentMarker = separateThread
        let ambientInputs = [ambientDaemon, daemonTree[1], inheritedPool,
                             entry(306, "worker", parent: inheritedPool.pid)]
        let oldFiles = [codex: Attribution.SessionFile(modifiedAt: now.addingTimeInterval(-1_200)),
                        separateThread: Attribution.SessionFile(modifiedAt: now.addingTimeInterval(-1_200))]
        let ambiguous = Attribution.build(from: ambientInputs, now: now, sessionFiles: oldFiles)
        precondition(ambiguous.leftoverCount == 0 && ambiguous.liveSessions.first?.state == .host)
        precondition(Set(ambiguous.liveSessions.flatMap(\.processes).flatMap(\.tree).map(\.pid)) == [301, 302, 306])
        precondition(Attribution.badgeSnapshot(from: ambientInputs, now: now, sessionFiles: oldFiles).leftoverCount == 0)
        let distinct = Attribution.build(from: [ambientDaemon, ownedServer, inheritedPool], now: now, sessionFiles: oldFiles)
        precondition(distinct.leftoverSessions.flatMap(\.processes).flatMap(\.tree).map(\.pid) == [301])
        precondition(distinct.liveSessions.first?.processes.map(\.id) == [302])
        let nestedCLI = entry(307, "codex", parent: ambientDaemon.pid)
        let cliWorker = entry(308, "node", parent: nestedCLI.pid, marker: codex, ports: ["8081"])
        let ownCLI = Attribution.build(from: ambientInputs + [nestedCLI, cliWorker], now: now, sessionFiles: oldFiles)
        precondition(ownCLI.liveSessions.first(where: { $0.agentPID == nestedCLI.pid })?.sessionID == codex.sessionID)
        precondition(ownCLI.liveSessions.first(where: { $0.agentPID == ambientDaemon.pid })?.state == .host)
        let idleDaemon = Attribution.build(from: [daemonTree[0]], now: now)
        precondition(idleDaemon.liveSessions.isEmpty && idleDaemon.leftoverSessions.isEmpty, "A daemon without tasks is not a session row")
        let noAgent = Attribution.build(from: Array(daemonTree.dropFirst()), now: now,
                                        sessionFiles: [codex: .init(modifiedAt: now)])
        precondition(noAgent.liveSessions.isEmpty && noAgent.leftoverSessions[0].state == .ended)

        let manual = Attribution.build(from: [entry(400, "python", ports: ["9000"])], now: now)
        precondition(manual.liveSessions.isEmpty && manual.leftoverSessions.isEmpty)
        precondition(manual.otherServers.count == 1 && manual.otherServers[0].entry.pid == 400)

        var browsers = [entry(500, "Google Chrome for Testing", marker: claude)]
        browsers += (1...5).map { entry(pid_t(500 + $0), "Google Chrome Helper", parent: 500, marker: claude) }
        let browser = Attribution.build(from: browsers, now: now)
        precondition(browser.leftoverCount == 1)
        precondition(browser.leftoverSessions[0].processes[0].role == .browser)
        precondition(browser.leftoverSessions[0].processes[0].tree.count == 6)
        precondition(Attribution.role(entry(600, "headless_shell")) == .browser)
        precondition(Attribution.role(entry(603, "npm", command: "npm exec @playwright/mcp --browser firefox")) == .mcp)
        precondition(Attribution.role(entry(605, "node", command: "\"npm exec @playwright/mcp --browser chrome\"")) == .mcp)
        precondition(Attribution.role(entry(606, "zsh", command: "zsh -c \"echo inspecting @playwright/mcp\"")) == .helper)
        precondition(!Attribution.isCodexDaemon(entry(604, "codex", command: "codex exec inspect /app-server-daemon/log")))
        let inline = "zsh -c " + String(repeating: "codex /app-server-daemon/bin/codex chrome ", count: 4_096)
        let inlineShell = entry(607, "zsh", command: inline)
        precondition(Attribution.executable(inline) == "zsh" && Attribution.agentKind(inlineShell) == nil)
        precondition(Attribution.role(entry(601, "firefox", command: "/cache/ms-playwright/firefox/firefox")) == .browser)
        precondition(Attribution.role(entry(602, "MiniBrowser", command: "/cache/ms-playwright/webkit/pw_run.sh")) == .browser)

        let cli = Attribution.build(from: [entry(700, "codex"), entry(701, "node", parent: 700, ports: ["3000"])], now: now)
        precondition(cli.liveSessions.count == 1 && cli.liveSessions[0].agentPID == 700)
        precondition(cli.liveSessions[0].sessionID == nil && cli.liveSessions[0].processes.count == 1)
        let helperOnly = Attribution.build(from: [entry(710, "codex-code-mode-host", marker: codex),
                                                 entry(711, "node", parent: 710, ports: ["3000"])], now: now)
        precondition(helperOnly.liveSessions.isEmpty && helperOnly.leftoverSessions.count == 1)
        precondition(helperOnly.leftoverSessions[0].processes.count == 1)

        let split = Attribution.build(from: [entry(800, "sh", marker: codex),
                                            entry(801, "vite", parent: 800, ports: ["8000"]),
                                            entry(802, "chromium", parent: 800)], now: now)
        precondition(split.leftoverCount == 2)
        precondition(split.leftoverSessions[0].processes.map(\.role) == [.server, .browser])
        precondition(Set(split.leftoverSessions[0].processes.flatMap(\.tree).map(\.pid)) == [800, 801, 802])

        // Markers override ancestry and cannot leak attribution across sessions or users.
        let second = AgentMarker(kind: .codex, sessionID: "second-synthetic")
        let separate = Attribution.build(from: [entry(900, "codex", marker: codex),
                                               entry(901, "node", parent: 900, marker: second, ports: ["1"])], now: now)
        precondition(separate.liveSessions.count == 2)
        var foreign = entry(902, "node", marker: codex, ports: ["2"])
        foreign = ProcessEntry(pid: foreign.pid, name: foreign.name, owner: "foreign", uid: getuid() + 1,
                               startedSeconds: 1, startedMicroseconds: 0, listeningPorts: foreign.listeningPorts,
                               agentMarker: codex)
        let foreignSnapshot = Attribution.build(from: [foreign], now: now)
        precondition(foreignSnapshot.leftoverSessions.isEmpty && foreignSnapshot.otherServers.count == 1)

        // A nested agent can inherit both kinds of marker. Its nearest agent wins.
        let inherited = [codex, claude]
        let nested = [entry(920, "claude"), entry(921, "node", parent: 920, marker: codex)]
        let resolvedClaude = ProcessService.resolvingMarkers(nested, candidates: [921: inherited])
        precondition(resolvedClaude[1].agentMarker == claude)
        let nestedCodex = [entry(922, "codex"), entry(923, "node", parent: 922, marker: claude)]
        let resolvedCodex = ProcessService.resolvingMarkers(nestedCodex, candidates: [923: inherited])
        precondition(resolvedCodex[1].agentMarker == codex)
        let plainTree = Attribution.build(from: [entry(930, "python", marker: claude),
                                                entry(931, "worker", parent: 930)], now: now)
        precondition(plainTree.leftoverCount == 1 && plainTree.leftoverSessions[0].processes[0].entry.pid == 930)

        let directories: Set<String> = ["/Users", "/Users/synthetic", "/Users/synthetic/my-project"]
        precondition(Attribution.claudeProjectPath("-Users-synthetic-my-project", directoryExists: directories.contains) == "/Users/synthetic/my-project")
        precondition(Attribution.claudeProjectPath("-gone-project-name", knownPaths: ["/gone/project-name"], directoryExists: { _ in false }) == "/gone/project-name")
        precondition(Attribution.claudeProjectPath("-gone-project", directoryExists: { _ in false }) == "/gone/project")

        let fallback = Attribution.build(from: [entry(950, "node", marker: claude, cwd: "")], now: now,
                                         sessionFiles: [claude: .init(modifiedAt: now, projectPath: "/fallback")])
        precondition(fallback.leftoverSessions[0].projectPath == "/fallback")
        let cyclic = Attribution.build(from: [entry(960, "sh", parent: 961, marker: codex),
                                             entry(961, "node", parent: 960, marker: codex)], now: now)
        precondition(cyclic.leftoverSessions[0].processes.flatMap(\.tree).count == 2)
        print("PASS: live Claude/MCP, orphan Codex/server wrappers, daemon mtime, manual server, browser helpers, CLI ancestry, session isolation, project fallback, cyclic parents")
    }
    static func checkBadgeCaptureParity() {
        let missing = AgentMarker(kind: .codex, sessionID: "missing-rollout")
        let detachedHost = AgentMarker(kind: .claude, sessionID: "known-live", hostPID: 150_012)
        var background = entry(150_015, "node", marker: claude, ports: ["8093"])
        background.backgroundTaskRun = "synthetic-task/run"
        let processes = [
            entry(150_001, "zsh", marker: claude),
            entry(150_002, "chrome", parent: 150_001),
            entry(150_003, "node", parent: 150_001, ports: ["8090"]),
            entry(150_006, "codex", command: "/home/app-server-daemon/bin/codex"),
            entry(150_007, "node", parent: 150_006, marker: codex, ports: ["8091"]),
            entry(150_008, "worker", parent: 150_007),
            entry(150_009, "node", parent: 150_006, marker: missing, ports: ["8092"]),
            entry(150_010, "mcp-server", parent: 150_006),
            entry(150_012, "claude"),
            entry(150_013, "chrome", marker: detachedHost),
            background,
            entry(150_016, "node", ports: ["8094"]),
            entry(150_020, "chrome", parent: 150_021, marker: claude),
            entry(150_021, "node", parent: 150_020, marker: claude, ports: ["8095"])
        ]
        let files: [AgentMarker: Attribution.SessionFile] = [codex: .init(modifiedAt: now.addingTimeInterval(-1_200))]
        let full = Attribution.build(from: processes, now: now, sessionFiles: files)
        let compact = processes.reversed().map { source -> ProcessEntry in
            var process = source
            process.workingDirectory = ""
            return process
        }
        let badge = Attribution.badgeSnapshot(from: compact, now: now, sessionFiles: files)
        precondition(full.leftoverCount == 5 && badge.leftoverCount == full.leftoverCount)
        precondition(badge.all.isEmpty && badge.leftoverSessions.isEmpty && badge.liveSessions.isEmpty && badge.otherServers.isEmpty)
        print("PASS: badge-only count matches full grouping for idle, ended, live, host, task and cyclic branches")
    }

    static func checkDeepAttributionAndGroupOrder() {
        let root: pid_t = 100_000
        let count: pid_t = 6_000
        let wrappers = (1..<count).map { offset in
            entry(root + offset, "sh", parent: root + offset - 1, marker: codex)
        }
        let server = entry(root + count, "node", parent: root + count - 1, ports: ["8080"])
        let processes = [entry(root, "codex")] + wrappers + [server]
        let snapshot = Attribution.build(from: processes, now: now)
        precondition(snapshot.leftoverSessions.isEmpty && snapshot.liveSessions.count == 1)
        let items = snapshot.liveSessions[0].processes
        precondition(items.map(\.id) == [server.pid])
        precondition(items[0].tree.map(\.pid) == Array((root + 1)...server.pid))

        let ordered = Attribution.grouped([
            entry(110_000, "node", ports: ["8080"]),
            entry(110_001, "worker", parent: 110_000),
            entry(110_002, "chrome", parent: 110_000),
            entry(110_003, "sh", parent: 110_000),
            entry(110_004, "worker", parent: 110_000)
        ].reversed())
        precondition(ordered.map(\.id) == [110_000, 110_002])
        precondition(ordered[0].tree.map(\.pid) == [110_000, 110_001, 110_003, 110_004])
        let tied = Attribution.grouped([
            entry(120_000, "sh"),
            entry(120_001, "worker", parent: 120_000),
            entry(120_002, "node", parent: 120_000, ports: ["8080"]),
            entry(120_003, "node", parent: 120_001, ports: ["8081"])
        ])
        precondition(tied.map(\.id) == [120_002, 120_003])
        precondition(tied[1].tree.map(\.pid) == [120_000, 120_001, 120_003])
        let cycle = [
            entry(130_002, "worker", parent: 130_001, marker: codex),
            entry(130_001, "worker", parent: 130_002, marker: codex)
        ]
        precondition(Attribution.grouped(cycle).first?.id == 130_002)
        precondition(Attribution.build(from: cycle, now: now).leftoverSessions.first?.processes.first?.id == 130_001)
        print("PASS: deep iterative ancestry and grouping, preserved subtree order and equal-rank wrapper choices")
    }

    static func checkParentBirths() {
        // A parent PID recycled in the same second cannot own the older child or its descendants.
        let newerAgent = entry(140_000, "codex", started: 5, microseconds: 500)
        let olderBridge = entry(140_001, "sh", parent: newerAgent.pid, started: 5, microseconds: 200)
        let bridged = entry(140_002, "worker", parent: olderBridge.pid, marker: codex, started: 5, microseconds: 600)
        let direct = entry(140_003, "worker", parent: newerAgent.pid, started: 5, microseconds: 500)
        let mixedAges = [newerAgent, olderBridge, bridged, direct]
        let ageCutoff = Attribution.build(from: mixedAges, now: now)
        precondition(ageCutoff.liveSessions.first?.processes.map(\.id) == [direct.pid])
        precondition(ageCutoff.leftoverSessions.first?.processes.map(\.id) == [bridged.pid])
        let defaultClaude = entry(140_004, "worker", parent: olderBridge.pid,
                                  marker: claude, started: 5, microseconds: 600)
        let ambiguous = ProcessService.resolvingMarkers([newerAgent, olderBridge, defaultClaude, direct],
            candidates: [defaultClaude.pid: [claude, codex], direct.pid: [claude, codex]])
        precondition(ambiguous[2].agentMarker == claude && ambiguous[3].agentMarker == codex)

        let replacement = entry(140_010, "node", marker: codex, ports: ["8000"], started: 5, microseconds: 500)
        let staleChild = entry(140_011, "worker", parent: replacement.pid, marker: codex, started: 5, microseconds: 200)
        let realChild = entry(140_012, "worker", parent: replacement.pid, marker: codex, started: 5, microseconds: 700)
        let groups = Attribution.grouped([replacement, staleChild, realChild])
        precondition(groups.map(\.id) == [replacement.pid, staleChild.pid])
        precondition(groups[0].tree.map(\.pid) == [replacement.pid, realChild.pid])
        print("PASS: both birth fields validate each parent edge, including attribution, marker resolution and stop groups")
    }

    static func checkSessionFileCache() throws {
        let manager = FileManager.default
        let home = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: home) }
        let cache = Attribution.SessionFileCache(home: home)
        let start = ContinuousClock.now
        let second = AgentMarker(kind: .codex, sessionID: "other-thread")
        let processes = [
            entry(40_001, "worker", marker: codex),
            entry(40_002, "worker", marker: second),
            entry(40_003, "worker", marker: claude, cwd: "/archive/with-hyphen")
        ]
        func create(_ relative: String, modified: Date) throws -> URL {
            let url = home.appendingPathComponent(relative)
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
            try manager.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
            return url
        }
        let first = try create(".codex/sessions/2026/rollout-2026-12-01-\(codex.sessionID).jsonl", modified: now)
        let duplicate = try create(".codex/sessions/2025/rollout-2025-12-01-\(codex.sessionID).jsonl",
                                   modified: now.addingTimeInterval(-10))
        _ = try create(".claude/projects/-archive-with-hyphen/\(claude.sessionID).jsonl", modified: now)
        let initial = cache.evidence(for: processes, now: start, wallTime: now).files
        precondition(initial[codex]?.modifiedAt == now && initial[second] == nil)
        precondition(initial[claude]?.projectPath == "/archive/with-hyphen")
        _ = try create(".codex/sessions/2026/rollout-2026-12-01-\(second.sessionID).jsonl", modified: now)
        let updated = now.addingTimeInterval(10)
        try manager.setAttributes([.modificationDate: updated], ofItemAtPath: duplicate.path)
        let cached = cache.evidence(for: processes, now: start.advanced(by: .seconds(5)), wallTime: now).files
        precondition(cached[codex]?.modifiedAt == updated && cached[second] == nil)
        try manager.removeItem(at: duplicate)
        try manager.removeItem(at: first)
        _ = try create(".codex/sessions/2026/rollout-next-\(codex.sessionID).jsonl", modified: updated)
        let removed = cache.evidence(for: processes, now: start.advanced(by: .seconds(10)), wallTime: now).files
        precondition(removed[codex] == nil && removed[second] == nil && removed[claude] != nil)
        let rediscovered = cache.evidence(for: processes, now: start.advanced(by: .seconds(60)), wallTime: now).files
        precondition(rediscovered[codex]?.modifiedAt == updated && rediscovered[second]?.modifiedAt == now)
        print("PASS: session archive discovery cooldown, fresh matched-file metadata, duplicate paths, deletion and rediscovery, Claude project decode")
    }

    static func checkCachedRolloutReplacement() throws {
        let manager = FileManager.default
        let home = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: home) }
        let archive = home.appendingPathComponent(".codex/sessions/2026/12", isDirectory: true)
        let firstDay = archive.appendingPathComponent("01", isDirectory: true)
        let secondDay = archive.appendingPathComponent("02", isDirectory: true)
        for day in [firstDay, secondDay] {
            try manager.createDirectory(at: day, withIntermediateDirectories: true)
        }
        let old = firstDay.appendingPathComponent("rollout-old-\(codex.sessionID).jsonl")
        try Data().write(to: old)
        let oldTime = now.addingTimeInterval(-1_200)
        try manager.setAttributes([.modificationDate: oldTime], ofItemAtPath: old.path)

        let processes = [
            entry(140_010, "codex", command: "/home/app-server-daemon/bin/codex"),
            entry(140_011, "node", parent: 140_010, marker: codex, ports: ["8080"])
        ]
        let cache = Attribution.SessionFileCache(home: home)
        let start = ContinuousClock.now
        func files(after seconds: Int) -> [AgentMarker: Attribution.SessionFile] {
            cache.evidence(for: processes, now: start.advanced(by: .seconds(seconds)), wallTime: now).files
        }
        let initial = files(after: 0)
        precondition(initial[codex]?.modifiedAt == oldTime)
        precondition(Attribution.build(from: processes, now: now, sessionFiles: initial).leftoverCount == 1)

        let fresh = secondDay.appendingPathComponent("rollout-new-\(codex.sessionID).jsonl")
        try Data().write(to: fresh)
        try manager.setAttributes([.modificationDate: now], ofItemAtPath: fresh.path)
        precondition(manager.fileExists(atPath: old.path))
        let uncertain = files(after: 5)
        precondition(Attribution.build(from: processes, now: now, sessionFiles: uncertain).leftoverCount == 0)
        precondition(files(after: 60)[codex]?.modifiedAt == now,
                     "Periodic rediscovery must include markers with an existing cached file")
        print("PASS: a warmed rollout cache excludes uncertain threads and discovers a newer file for a positive hit")
    }

    static func checkCodexIndexLifetime() throws {
        let manager = FileManager.default
        let home = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: home) }
        let archive = home.appendingPathComponent(".codex/sessions/2026/12/01", isDirectory: true)
        try manager.createDirectory(at: archive, withIntermediateDirectories: true)
        let old = archive.appendingPathComponent("rollout-old-\(codex.sessionID).jsonl")
        try Data().write(to: old)
        let oldTime = now.addingTimeInterval(-1_200)
        try manager.setAttributes([.modificationDate: oldTime], ofItemAtPath: old.path)
        let start = ContinuousClock.now
        let codexWorker = entry(152_001, "worker", marker: codex)
        let claudeWorker = entry(152_002, "worker", marker: claude)
        let cache = Attribution.SessionFileCache(home: home)
        func files(_ offset: Int, _ processes: [ProcessEntry]) -> [AgentMarker: Attribution.SessionFile] {
            cache.evidence(for: processes, now: start.advanced(by: .seconds(offset)), wallTime: now).files
        }
        precondition(files(0, [codexWorker])[codex]?.modifiedAt == oldTime)
        precondition(files(60, [codexWorker])[codex]?.modifiedAt == oldTime)
        precondition(files(61, [claudeWorker]).isEmpty)
        let new = archive.appendingPathComponent("rollout-new-\(codex.sessionID).jsonl")
        try manager.moveItem(at: old, to: new)
        try manager.setAttributes([.modificationDate: now], ofItemAtPath: new.path)
        precondition(files(62, [codexWorker])[codex]?.modifiedAt == now,
                     "A new Codex capture must discover the current archive after all Codex interest was dropped")
        print("PASS: unchanged Codex directory index retains its hit and is discarded when Codex interest ends")
    }

    static func checkArchiveMissBackoff() throws {
        let manager = FileManager.default
        let home = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: home) }
        let archive = home.appendingPathComponent(".codex/sessions/2026/12/01", isDirectory: true)
        try manager.createDirectory(at: archive, withIntermediateDirectories: true)
        let cache = Attribution.SessionFileCache(home: home)
        let start = ContinuousClock.now
        let missing = entry(151_001, "worker", marker: codex)
        func files(after seconds: Int, for processes: [ProcessEntry] = [missing]) -> [AgentMarker: Attribution.SessionFile] {
            cache.evidence(for: processes, now: start.advanced(by: .seconds(seconds)), wallTime: now).files
        }
        precondition(files(after: 0).isEmpty)
        precondition(files(after: 120).isEmpty)
        let path = archive.appendingPathComponent("rollout-ready-\(codex.sessionID).jsonl")
        try Data().write(to: path)
        precondition(files(after: 180).isEmpty && files(after: 359).isEmpty,
                     "An unchanged set of missing IDs must back off after each unsuccessful attempt")
        precondition(files(after: 360)[codex] != nil)

        let other = AgentMarker(kind: .codex, sessionID: "new-wanted-thread")
        let secondCache = Attribution.SessionFileCache(home: home)
        try manager.removeItem(at: path)
        precondition(secondCache.evidence(for: [missing], now: start, wallTime: now).files.isEmpty)
        precondition(secondCache.evidence(for: [missing], now: start.advanced(by: .seconds(120)), wallTime: now).files.isEmpty)
        try Data().write(to: archive.appendingPathComponent("rollout-ready-\(other.sessionID).jsonl"))
        let newlyWanted = [missing, entry(151_002, "worker", marker: other)]
        let discovered = secondCache.evidence(for: newlyWanted, now: start.advanced(by: .seconds(180)), wallTime: now).files
        precondition(discovered[other] != nil && discovered[codex] == nil)
        print("PASS: archive misses back off and rediscover; new markers keep the normal interval")
    }

    static func checkDisplayNames() {
        let cases: [(String, String, String)] = [
            ("node", "node --env-file=.env ./node_modules/.bin/vite --host 127.0.0.1 --port 8000", "vite"),
            ("npm exec", "npm exec @playwright/mcp@0.0.83 --headless", "playwright-mcp"),
            ("node", "node /cache/node_modules/.bin/playwright-mcp", "playwright-mcp"),
            ("node", "node /cache/node_modules/@playwright/mcp/cli.js --browser chrome", "playwright-mcp"),
            ("node", "node /cache/node_modules/vite/bin/vite.js --port 8000", "vite"),
            ("node", "node /cache/node_modules/next/dist/bin/next dev --port 3000", "next dev"),
            ("node", "node /cache/node_modules/tsx/dist/cli.mjs watch ./server.ts", "tsx watch"),
            ("python3", "python3 -m http.server 8080", "http.server"),
            ("Python", "/opt/Python -I /project/_supervise.py --secret never-show-this", "_supervise.py"),
            ("Python", "/opt/Python.app/Contents/MacOS/Python -I /project/_supervise.py", "_supervise.py"),
            ("python3.14", "python3.14 -u -m uvicorn app:main --host 127.0.0.1", "uvicorn"),
            ("python3", "python3 -m pytest /project/tests --verbose", "pytest"),
            ("python3", "python3 -X dev /project/worker.py --password never-show-this", "worker.py"),
            ("ruby", "ruby -r json /project/worker.rb --password never-show-this", "worker.rb"),
            ("java", "java -Xmx512m -jar /project/service.jar --token never-show-this", "service"),
            ("java", "java -cp /project/classes com.example.Server --port 9000", "com.example.Server"),
            ("bun", "bun run /project/server.ts --port 8000", "server.ts"),
            ("deno", "deno run --allow-net /project/server.ts --port 8000", "server.ts"),
            ("npx", "npx -y @playwright/mcp@0.0.83 --headless", "playwright-mcp"),
            ("pnpm", "pnpm exec next dev --port 3000", "next dev"),
            ("pnpm", "pnpm dlx @playwright/mcp --headless", "playwright-mcp"),
            ("yarn", "yarn exec tsx watch ./server.ts", "tsx watch"),
            ("npm", "npm exec --package=@playwright/mcp -- playwright-mcp --headless", "playwright-mcp"),
            ("npx", "npx --cache /cache -p @playwright/mcp playwright-mcp", "playwright-mcp"),
            ("npm run dev", "npm run dev -- --port 3000", "npm run dev"),
            ("node", "node --env-file .env --require /project/setup.js ./server.js --port 8080", "server"),
            ("node", "node --loader=tsx /project/server.ts --auth never-show-this", "server.ts"),
            ("node", "node --eval \"never-show-this\"", "node"),
            ("python3", "python3 -c \"never-show-this\"", "python3"),
            ("node", "node --unknown-option never-show-this /project/server.js", "node"),
            ("npm", "npm exec --unknown-option never-show-this vite", "npm"),
            ("node", "node \"/project with spaces/server.js\" --port 8000", "server"),
            ("Google Chrome Helper", "\"/Applications/Google Chrome for Testing.app/Contents/Frameworks/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper\" --type=renderer", "Google Chrome for Testing"),
            ("Firefox", "/Applications/Firefox.app/Contents/MacOS/firefox --headless", "Firefox"),
            ("vite", "/project/node_modules/.bin/vite preview --port 8000", "vite preview"),
            ("pytest", "/project/.venv/bin/pytest --verbose /project/tests", "pytest"),
            ("sleep", "/bin/sleep 60", "sleep"),
            ("node", "\"npm exec @playwright/mcp --headless\"", "playwright-mcp"),
            ("node", "\"npm exec @playwright/mcp@0.0.83\" \"\" \"\"", "playwright-mcp"),
            ("node", "\"node /cache/node_modules/.bin/vite --host 127.0.0.1\"", "vite"),
            ("fallback", "", "fallback")
        ]
        for (index, item) in cases.enumerated() {
            var process = entry(10_000, item.0, command: item.1)
            process.command = item.1
            let result = process.displayName
            precondition(result == item.2, "displayName case \(index): expected \(item.2), got \(result)")
            precondition(result.count <= 32 && !result.contains("/") && !result.contains("never-show-this"))
        }
        let long = String(repeating: "Ж", count: 40)
        precondition(entry(10_001, long, command: "").displayName.count == 32)
        print("PASS: displayName table (\(cases.count) command forms), 32-character limit, no paths/option values")
    }

    static func checkNoiseAndApplicationExclusion() {
        let tree = [
            entry(1_000, "claude", marker: claude),
            entry(1_001, "sed", parent: 1_000, marker: claude, started: 9_995),
            entry(1_002, "cut", parent: 1_000, marker: claude, started: 9_980, microseconds: 1),
            entry(1_003, "sleep", parent: 1_000, marker: claude, started: 9_980),
            entry(1_004, "sh", parent: 1_000, marker: claude, started: 9_999),
            entry(1_005, "chromium", parent: 1_000, marker: claude, started: 9_999),
            entry(1_006, "node", parent: 1_000, command: "node /cache/node_modules/@playwright/mcp/cli.js", marker: claude, started: 9_999),
            entry(1_007, "server", parent: 1_000, marker: claude, ports: ["8000"], started: 9_999),
            entry(1_008, "sh", parent: 1_000, marker: claude, started: 9_999),
            entry(1_009, "vite", parent: 1_008, marker: claude, ports: ["8001"], started: 9_999)
        ]
        let active = Attribution.build(from: tree, now: now)
        let visible = Set(active.liveSessions[0].processes.map(\.id))
        precondition(visible == [1_003, 1_005, 1_006, 1_007, 1_009])
        precondition(active.liveSessions[0].processes.first { $0.id == 1_009 }!.tree.contains { $0.pid == 1_008 })
        let ended = Attribution.build(from: Array(tree.dropFirst()), now: now)
        precondition(ended.leftoverSessions[0].processes.contains { $0.id == 1_001 })
        precondition(ended.leftoverSessions[0].processes.contains { $0.id == 1_002 })
        precondition(ended.leftoverSessions[0].processes.contains { $0.id == 1_004 })
        var idleTree = tree.map { entry -> ProcessEntry in var changed = entry; changed.agentMarker = codex; return changed }
        idleTree[0] = entry(1_000, "codex", command: "/home/app-server-daemon/bin/codex")
        let idle = Attribution.build(from: idleTree, now: now, sessionFiles: [codex: .init(modifiedAt: now.addingTimeInterval(-1_200))])
        precondition(idle.leftoverSessions[0].state == .idle(seconds: 1_200))
        precondition(idle.leftoverSessions[0].processes.contains { $0.id == 1_001 })

        let appCopies = [entry(getpid(), "checks", marker: claude),
                         entry(1_100, "ProcessesMenu", command: "/Applications/ProcessesMenu.app/Contents/MacOS/ProcessesMenu", marker: claude, ports: ["8000"]),
                         entry(1_101, "renamed", command: "\"/project with spaces/ProcessesMenu\"", marker: claude)]
        let excluded = Attribution.build(from: appCopies, now: now)
        precondition(excluded.liveSessions.isEmpty && excluded.leftoverSessions.isEmpty && excluded.otherServers.isEmpty)
        precondition(excluded.all.count == appCopies.count)
        let root = Attribution.build(from: [entry(1_200, "server", marker: claude, cwd: "/")], now: now)
        precondition(root.leftoverSessions[0].projectPath.isEmpty && root.leftoverSessions[0].projectName == "—")
        print("PASS: 20-second active noise boundary, server/browser/MCP exemptions, wrapper stop tree, ended/idle preservation, own/app-copy exclusion, root project normalization")
    }

    static func checkRecentDetachedCodex() {
        let daemon = entry(2_300, "codex", command: "/home/app-server-daemon/bin/codex")
        let worker = entry(2_301, "node", marker: codex, ports: ["8080"])
        let fresh = [codex: Attribution.SessionFile(modifiedAt: now.addingTimeInterval(-30))]
        let old = [codex: Attribution.SessionFile(modifiedAt: now.addingTimeInterval(-601))]
        let inputs = [daemon, worker]
        let snapshot = Attribution.build(from: inputs, now: now, sessionFiles: fresh)
        precondition(snapshot.leftoverSessions.first?.processes.map(\.id) == [worker.pid])
        precondition(snapshot.leftoverSessions.first?.state == .unverified && snapshot.leftoverCount == 1)
        precondition(snapshot.liveSessions.isEmpty && snapshot.bulkStopSessions.isEmpty)
        precondition(Attribution.badgeSnapshot(from: inputs, now: now, sessionFiles: fresh).leftoverCount == 1)
        let stale = Attribution.build(from: inputs, now: now, sessionFiles: old)
        precondition(stale.leftoverSessions.first?.state == .unverified && stale.bulkStopSessions.isEmpty)
        precondition(Attribution.build(from: [worker], now: now, sessionFiles: fresh).bulkStopSessions.first?.state == .ended)
        let foreignDaemon = ProcessEntry(pid: daemon.pid, name: daemon.name, owner: "synthetic",
                                         uid: getuid() + 1, startedSeconds: daemon.startedSeconds,
                                         startedMicroseconds: 0, command: daemon.command)
        precondition(Attribution.build(from: [foreignDaemon, worker], now: now, sessionFiles: fresh).bulkStopSessions.count == 1)
        print("PASS: an unrelated daemon leaves detached Codex workers visible and withholds bulk stop without verified root coverage")
    }

    static func checkDetachedRolloutCooldown() throws {
        let manager = FileManager.default
        let home = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: home) }
        let archive = home.appendingPathComponent(".codex/sessions/2026/12/02", isDirectory: true)
        try manager.createDirectory(at: archive, withIntermediateDirectories: true)
        let warm = AgentMarker(kind: .codex, sessionID: "warm-fixture")
        let missing = AgentMarker(kind: .codex, sessionID: "missing-fixture")
        func writeRollout(for marker: AgentMarker) throws {
            let file = archive.appendingPathComponent("rollout-fixture-\(marker.sessionID).jsonl")
            try Data().write(to: file)
            try manager.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
        }
        try writeRollout(for: warm)
        let daemon = entry(2_310, "codex", command: "/home/app-server-daemon/bin/codex")
        let attached = entry(2_311, "node", parent: daemon.pid, marker: warm)
        let missingWorker = entry(2_312, "node", marker: missing, ports: ["8080"])
        let detached = entry(2_313, "node", marker: codex, ports: ["8081"])
        let before = [daemon, attached, missingWorker]
        let after = before + [detached]
        let cache = Attribution.SessionFileCache(home: home)
        let start = ContinuousClock.now
        let alternateArchive = home.appendingPathComponent("alternate/sessions/2026/12/02", isDirectory: true)
        try manager.createDirectory(at: alternateArchive, withIntermediateDirectories: true)
        let alternateRollout = alternateArchive.appendingPathComponent("rollout-fixture-\(missing.sessionID).jsonl")
        try Data().write(to: alternateRollout)
        try manager.setAttributes([.modificationDate: now], ofItemAtPath: alternateRollout.path)
        let initial = cache.evidence(for: before, now: start, wallTime: now)
        precondition(initial.files[warm] != nil && initial.files[missing] == nil)
        let missingDefault = Attribution.build(from: before, now: now, evidence: initial)
        precondition(missingDefault.leftoverSessions.first { $0.sessionID == missing.sessionID }?.state == .unverified)
        precondition(missingDefault.bulkStopSessions.isEmpty)

        try writeRollout(for: codex)
        for delay in [5, 10, 60] {
            let evidence = cache.evidence(for: after, now: start.advanced(by: .seconds(delay)), wallTime: now)
            precondition((evidence.files[codex] == nil) == (delay < 60))
            let full = Attribution.build(from: after, now: now, evidence: evidence)
            precondition(full.leftoverSessions.first { $0.sessionID == codex.sessionID }?.state == .unverified)
            precondition(full.bulkStopSessions.isEmpty)
            let badge = Attribution.build(from: after, now: now, evidence: evidence, badgeOnly: true)
            precondition(badge.leftoverCount == full.leftoverCount && badge.leftoverCount == 2)
        }
        print("PASS: unknown and stale directory coverage protect detached workers through cooldown and full recapture")
    }

    static func checkDetachedHosts() {
        let marker = AgentMarker(kind: .claude, sessionID: "detached-synthetic", hostPID: 2_000)
        let plain = AgentMarker(kind: .claude, sessionID: marker.sessionID)
        let host = entry(2_000, "claude", cwd: "/host-project")
        let detached = entry(2_001, "node", command: "node /cache/node_modules/@playwright/mcp/cli.js", marker: marker)
        let unlinked = entry(2_002, "Python", command: "python3 /project/_supervise.py", marker: plain)
        let snapshot = Attribution.build(from: [host, detached, unlinked], now: now)
        precondition(snapshot.leftoverSessions.isEmpty && snapshot.liveSessions.count == 1)
        let session = snapshot.liveSessions[0]
        precondition(session.agentPID == host.pid && session.state == .active && session.projectPath == "/host-project")
        precondition(session.sessionID == marker.sessionID && session.processes.count == 2)
        precondition(Set(session.processes.flatMap(\.tree).map(\.pid)) == [2_001, 2_002])
        // PID ordering/input ordering and host metadata must not produce extra pid-only sessions.
        let reversed = Attribution.build(from: [unlinked, detached, host], now: now)
        precondition(reversed.liveSessions.count == 1 && reversed.leftoverSessions.isEmpty)
        precondition(reversed.liveSessions[0].agentPID == host.pid)

        let absent = Attribution.build(from: [detached, unlinked], now: now)
        precondition(absent.liveSessions.isEmpty && absent.leftoverSessions.count == 1)
        precondition(absent.leftoverSessions[0].state == .ended && absent.leftoverSessions[0].agentPID == nil)
        let reused = Attribution.build(from: [entry(2_000, "sleep"), detached], now: now)
        precondition(reused.liveSessions.isEmpty && reused.leftoverSessions[0].state == .ended)
        let wrongKind = Attribution.build(from: [entry(2_000, "codex"), detached], now: now)
        precondition(wrongKind.leftoverSessions.count == 1 && wrongKind.leftoverSessions[0].state == .ended)
        let newerHost = Attribution.build(from: [entry(2_000, "claude", started: 2), detached], now: now)
        precondition(newerHost.leftoverSessions.count == 1 && newerHost.leftoverSessions[0].state == .ended)
        let newerMicroseconds = Attribution.build(from: [entry(2_000, "claude", microseconds: 1), detached], now: now)
        precondition(newerMicroseconds.leftoverSessions[0].state == .ended)
        let foreignHost = ProcessEntry(pid: 2_000, name: "claude", owner: "foreign", uid: getuid() + 1,
                                       startedSeconds: 1, startedMicroseconds: 0)
        let foreign = Attribution.build(from: [foreignHost, detached], now: now)
        precondition(foreign.liveSessions.isEmpty && foreign.leftoverSessions[0].state == .ended)

        // The host mechanism is generic: future marker providers can attach a Kimi/Cursor host.
        for (offset, kind) in [AgentKind.kimi, .cursor, .codex].enumerated() {
            let pid = pid_t(2_100 + offset)
            let future = AgentMarker(kind: kind, sessionID: "future-synthetic", hostPID: pid)
            let futureSnapshot = Attribution.build(from: [entry(pid, kind.rawValue), entry(pid + 10, "sleep", marker: future)], now: now)
            precondition(futureSnapshot.leftoverSessions.isEmpty && futureSnapshot.liveSessions.count == 1)
            precondition(futureSnapshot.liveSessions[0].agentPID == pid)
        }

        let daemon = entry(2_200, "codex", command: "/home/app-server-daemon/bin/codex")
        let threadHost = AgentMarker(kind: .codex, sessionID: "daemon-detached", hostPID: daemon.pid)
        let threadPlain = AgentMarker(kind: .codex, sessionID: threadHost.sessionID)
        let child = entry(2_201, "server", marker: threadHost, ports: ["8080"])
        let canonicalMetadata = Attribution.build(from: [daemon, child], now: now,
                                                 sessionFiles: [threadPlain: .init(modifiedAt: now)])
        precondition(canonicalMetadata.liveSessions.count == 1 && canonicalMetadata.leftoverSessions.isEmpty)
        let decoratedMetadata = Attribution.build(from: [daemon, child], now: now,
                                                 sessionFiles: [threadHost: .init(modifiedAt: now)])
        precondition(decoratedMetadata.liveSessions.count == 1 && decoratedMetadata.leftoverSessions.isEmpty)
        let duplicateMetadata = Attribution.build(from: [daemon, child], now: now,
                                                 sessionFiles: [threadPlain: .init(modifiedAt: now.addingTimeInterval(-1_200)),
                                                                threadHost: .init(modifiedAt: now)])
        precondition(duplicateMetadata.liveSessions.count == 1 && duplicateMetadata.leftoverSessions.isEmpty)
        print("PASS: detached live/dead/reused/wrong-kind/foreign hosts, birth identity guard, mixed host/no-host single session, future kinds, canonical daemon metadata")
    }

}

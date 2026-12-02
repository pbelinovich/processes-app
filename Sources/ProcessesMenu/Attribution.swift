import Foundation
import Darwin

enum Attribution {
    /// Active-session transient commands become visible only after this age.
    static let activeProcessMinimumAge: TimeInterval = 20
    private static let codexIdleAge: TimeInterval = 600

    static func isApplicationProcess(_ entry: ProcessEntry) -> Bool {
        entry.pid == getpid() || (executable(entry) as NSString).lastPathComponent == "ProcessesMenu" ||
            (entry.command.isEmpty && entry.name == "ProcessesMenu")
    }

    /// hostPID is evidence about a session, never part of its identity.
    static func sessionIdentity(_ marker: AgentMarker) -> AgentMarker {
        AgentMarker(kind: marker.kind, sessionID: marker.sessionID)
    }

    struct SessionFile: Sendable {
        let modifiedAt: Date
        var projectPath: String = ""
    }

    struct SessionFileEvidence: Sendable {
        var files: [AgentMarker: SessionFile] = [:]
        var verifiedMissingCodexIDs: Set<String> = []
    }

    static func snapshot() -> AttributedSnapshot {
        let processes = ProcessService.snapshot()
        let now = Date()
        let evidence = sessionFileCache.evidence(for: processes, wallTime: now)
        return build(from: processes, now: now, evidence: evidence)
    }

    static func badgeSnapshot() -> AttributedSnapshot {
        let processes = ProcessService.attributionEntries()
        let now = Date()
        let evidence = sessionFileCache.evidence(for: processes, wallTime: now, includeProjects: false)
        return build(from: processes, now: now, evidence: evidence, badgeOnly: true)
    }

    static func badgeSnapshot(from processes: [ProcessEntry], now: Date,
                              sessionFiles: [AgentMarker: SessionFile]) -> AttributedSnapshot {
        build(from: processes, now: now, evidence: .init(files: sessionFiles), badgeOnly: true)
    }

    /// The two-argument contract stays pure; disk metadata is injected only by snapshot().
    static func build(from processes: [ProcessEntry], now: Date) -> AttributedSnapshot {
        build(from: processes, now: now, evidence: .init())
    }

    static func build(from processes: [ProcessEntry], now: Date,
                      sessionFiles: [AgentMarker: SessionFile]) -> AttributedSnapshot {
        build(from: processes, now: now, evidence: .init(files: sessionFiles))
    }

    static func build(from processes: [ProcessEntry], now: Date,
                      evidence: SessionFileEvidence, badgeOnly: Bool = false) -> AttributedSnapshot {
        let filesBySession = Dictionary(evidence.files.map { (sessionIdentity($0.key), $0.value) }, uniquingKeysWith: { first, second in
            if first.modifiedAt != second.modifiedAt { return first.modifiedAt > second.modifiedAt ? first : second }
            return first.projectPath < second.projectPath ? second : first
        })
        // Background task runs belong to this app, never to an agent session (and never count as left behind).
        let owned = processes.filter { $0.uid == getuid() && !isApplicationProcess($0) && $0.backgroundTaskRun == nil }
        let byPID = Dictionary(owned.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        let agents = Dictionary(owned.compactMap { entry in
            agentKind(entry).map { (entry.pid, $0) }
        }, uniquingKeysWith: { first, _ in first })

        let ancestry = ProcessAncestry(byPID)
        let liveAgents = agents.filter { !isAgentHelper(byPID[$0.key]!) }
        let daemonPIDs = Set(liveAgents.keys.filter { isCodexDaemon(byPID[$0]!) })
        let liveAgentPIDs = Dictionary(uniqueKeysWithValues: liveAgents.keys.map { ($0, $0) })
        let nearestAgent = ancestry.nearest(liveAgentPIDs)
        let rawMarkers = byPID.compactMapValues(\.agentMarker).filter { !daemonPIDs.contains($0.key) }
        let markerKinds = Set(rawMarkers.values.map(\.kind))
        var nearestAgentOfKind: [AgentKind: [pid_t: pid_t]] = [:]
        for kind in markerKinds {
            let matching = Dictionary(uniqueKeysWithValues: liveAgents.compactMap { pid, value in
                value == kind ? (pid, pid) : nil
            })
            nearestAgentOfKind[kind] = ancestry.nearest(matching)
        }
        func validatedHost(_ marker: AgentMarker, for entry: ProcessEntry) -> ProcessEntry? {
            guard let pid = marker.hostPID, pid > 1, let host = byPID[pid],
                  liveAgents[pid] == marker.kind, host.wasBorn(noLaterThan: entry)
            else { return nil }
            return host
        }
        let ambientMarkers = daemonPIDs.reduce(into: [pid_t: AgentMarker]()) { $0[$1] = byPID[$1]?.agentMarker }
        let nearestDaemon = ambientMarkers.isEmpty ? [:] :
            ancestry.nearest(Dictionary(uniqueKeysWithValues: daemonPIDs.map { ($0, $0) }))
        // An inherited ambient marker alone is not evidence that a shared daemon child belongs to a thread.
        let explicitMarkers = rawMarkers.filter { pid, marker in
            guard let daemon = nearestDaemon[pid], let ambient = ambientMarkers[daemon],
                  sessionIdentity(marker) == sessionIdentity(ambient) else { return true }
            if let host = validatedHost(marker, for: byPID[pid]!), !daemonPIDs.contains(host.pid) { return true }
            return nearestAgentOfKind[marker.kind]?[pid].map { agent in
                !daemonPIDs.contains(agent) && nearestDaemon[agent] == daemon
            } ?? false
        }
        let nearestMarker = ancestry.nearest(explicitMarkers, stoppingAt: daemonPIDs)
        // An agent often sets its session marker only in its children's environment.
        var agentMarkers: [pid_t: Set<AgentMarker>] = [:]
        var markerAgents: [AgentMarker: ProcessEntry] = [:]
        var hostAgents: [AgentMarker: ProcessEntry] = [:]
        for entry in owned {
            guard let rawMarker = explicitMarkers[entry.pid] else { continue }
            let marker = sessionIdentity(rawMarker)
            // Code mode hosts are implementation helpers, not proof that a CLI session is alive.
            if let pid = nearestAgentOfKind[marker.kind]?[entry.pid], let agent = byPID[pid] {
                if markerAgents[marker] == nil || agent.pid < markerAgents[marker]!.pid {
                    markerAgents[marker] = agent
                }
            }
            if let host = validatedHost(rawMarker, for: entry) {
                let pid = host.pid
                if hostAgents[marker] == nil || pid < hostAgents[marker]!.pid { hostAgents[marker] = host }
            }
        }
        // An explicit validated host wins even when the orchestrator detached its children.
        markerAgents.merge(hostAgents, uniquingKeysWith: { _, host in host })
        for (marker, agent) in markerAgents { agentMarkers[agent.pid, default: []].insert(marker) }
        struct Identity {
            let kind: AgentKind
            let marker: AgentMarker?
            let agent: ProcessEntry?
            var key: String { marker.map { "\(kind.rawValue):\($0.sessionID)" } ?? "\(kind.rawValue):pid:\(agent!.pid)" }
        }
        var identities: [String: Identity] = [:]
        var members: [String: [ProcessEntry]] = [:]
        var assigned: Set<pid_t> = []
        for entry in owned {
            let identity: Identity?
            if let rawMarker = nearestMarker[entry.pid] {
                let marker = sessionIdentity(rawMarker)
                identity = Identity(kind: marker.kind, marker: marker, agent: markerAgents[marker])
            } else if let pid = nearestAgent[entry.pid], let agent = byPID[pid], let kind = liveAgents[pid] {
                let markers = agentMarkers[agent.pid] ?? []
                // A Codex daemon's unmarked children can be shared across threads.
                let marker = !daemonPIDs.contains(pid) && markers.count == 1 ? markers.first : nil
                identity = Identity(kind: kind, marker: marker, agent: agent)
            } else {
                identity = nil
            }
            guard let identity else { continue }
            identities[identity.key] = identity
            if !badgeOnly { assigned.insert(entry.pid) }
            if agents[entry.pid] == nil { members[identity.key, default: []].append(entry) }
        }
        var live: [AgentSession] = []
        var leftover: [AgentSession] = []
        var badgeCount = 0
        let keys = badgeOnly ? Array(identities.keys) : identities.keys.sorted()
        for key in keys {
            let identity = identities[key]!
            let entries = members[key] ?? []
            let file = identity.marker.flatMap { filesBySession[$0] }
            let state: SessionState
            if let agent = identity.agent {
                if daemonPIDs.contains(agent.pid) && identity.marker == nil {
                    // Unmarked children (e.g. MCP pools) belong to the daemon and live as long as it does.
                    state = .host
                } else if daemonPIDs.contains(agent.pid) {
                    // A daemon's existence says nothing about a particular thread's activity.
                    let age = file.map { max(0, now.timeIntervalSince($0.modifiedAt)) }
                    // Exclude a live thread from bulk stopping until we have evidence it is idle.
                    state = age.map { $0 <= codexIdleAge ? .active : .idle(seconds: Int($0)) } ?? .active
                } else { state = .active }
            } else if let marker = identity.marker, marker.kind == .codex, !daemonPIDs.isEmpty {
                let mayBeActive = file.map { now.timeIntervalSince($0.modifiedAt) <= codexIdleAge } ??
                    !evidence.verifiedMissingCodexIDs.contains(marker.sessionID)
                state = mayBeActive ? .unverified : .ended
            } else { state = .ended }
            if badgeOnly {
                if state != .active && state != .host {
                    badgeCount += assembleGroups(entries, cycleOrder: nil, buildItems: false).count
                }
                continue
            }
            let entriesByPID = entries.sorted { $0.pid < $1.pid }
            let items = assembleGroups(entriesByPID, cycleOrder: entriesByPID, buildItems: true).items.filter { item in
                guard state == .active, item.role == .other || item.role == .helper,
                      item.entry.listeningPorts.isEmpty else { return true }
                let started = Double(item.entry.startedSeconds) + Double(item.entry.startedMicroseconds) / 1_000_000
                return now.timeIntervalSince1970 - started >= activeProcessMinimumAge
            }
            let project = [identity.agent?.workingDirectory ?? "",
                           entriesByPID.first(where: { !$0.workingDirectory.isEmpty })?.workingDirectory ?? "",
                           file?.projectPath ?? ""].first(where: { !$0.isEmpty }) ?? ""
            let session = AgentSession(id: key, kind: identity.kind, sessionID: identity.marker?.sessionID,
                                       agentPID: identity.agent?.pid, projectPath: project == "/" ? "" : project,
                                       startedSeconds: ([identity.agent].compactMap { $0 } + entries).map(\.startedSeconds).min() ?? 0,
                                       state: state, processes: items)
            if state == .active || (state == .host && !items.isEmpty) { live.append(session) }
            else if !items.isEmpty { leftover.append(session) }
        }
        if badgeOnly {
            return AttributedSnapshot(liveSessions: [], leftoverSessions: [], otherServers: [], all: [], badgeCount: badgeCount)
        }
        let other = processes.filter { !isApplicationProcess($0) && !assigned.contains($0.pid) && !$0.listeningPorts.isEmpty }
            .map { AttributedProcess(entry: $0, role: .server, depth: 0, tree: [$0]) }
        return AttributedSnapshot(liveSessions: live, leftoverSessions: leftover,
                                  otherServers: other, all: processes)
    }

    static func executable(_ command: String) -> String {
        let first: String
        if command.first == "\"" { first = String(command.dropFirst().prefix { $0 != "\"" }) }
        else { first = String(command.drop(while: { $0 == " " }).prefix { $0 != " " }) }
        return launcherOrExecutable(first)
    }

    static func executable(_ entry: ProcessEntry) -> String {
        if let argv = entry.argv { return launcherOrExecutable(argv.first ?? "") }
        return executable(entry.command)
    }

    private static func launcherOrExecutable(_ first: String) -> String {
        // setproctitle can replace argv[0] with "npm exec … --browser chrome".
        // Its arguments must not make npm itself look like a Chrome executable.
        return ProcessDisplayName.launchers.first(where: { first.hasPrefix($0 + " ") }) ?? first
    }

    static func agentKind(_ entry: ProcessEntry) -> AgentKind? {
        let name = entry.name.lowercased()
        let basename = (executable(entry) as NSString).lastPathComponent.lowercased()
        let names = [name, basename]
        if names.contains("claude") || names.contains("claude-code") { return .claude }
        if names.contains("codex") || names.contains("codex-code-mode-host") { return .codex }
        if names.contains("kimi") || names.contains("kimi-cli") { return .kimi }
        if names.contains("cursor") || names.contains("cursor-agent") { return .cursor }
        return nil
    }

    static func isAgentHelper(_ entry: ProcessEntry) -> Bool {
        entry.name.lowercased() == "codex-code-mode-host" || (executable(entry) as NSString).lastPathComponent == "codex-code-mode-host"
    }

    static func isCodexDaemon(_ entry: ProcessEntry) -> Bool {
        agentKind(entry) == .codex && executable(entry).contains("/app-server-daemon/")
    }

    static func role(_ entry: ProcessEntry) -> ProcessRole {
        let text = (entry.name + " " + entry.command).lowercased()
        // MCP's --browser chrome argument is not a browser executable.
        let executable = executable(entry)
        let nameAndExecutable = (entry.name + " " + executable).lowercased()
        if nameAndExecutable.contains("chrome") || nameAndExecutable.contains("chromium") || nameAndExecutable.contains("headless_shell") ||
            ((nameAndExecutable.contains("webkit") || nameAndExecutable.contains("firefox")) &&
             (text.contains("playwright") || text.contains("ms-playwright"))) { return .browser }
        if !entry.listeningPorts.isEmpty { return .server }
        let shellNames = ["sh", "bash", "zsh", "fish"]
        let isShell = shellNames.contains((executable as NSString).lastPathComponent.lowercased()) || shellNames.contains(entry.name.lowercased())
        // Shell payloads often contain inspection/test source mentioning MCP. They are wrappers,
        // not MCP servers; an actual MCP child still supplies the group's representative.
        if !isShell && (text.contains("@playwright/mcp") || text.contains("mcp-server") || text.contains("/mcp/") ||
            text.contains(" mcp ") || text.hasSuffix(" mcp")) { return .mcp }
        let name = entry.name.lowercased()
        if ["sh", "bash", "zsh", "fish", "npm", "npx", "env"].contains(name) ||
            text.hasPrefix("npm run ") || text.hasPrefix("npm exec ") { return .helper }
        return .other
    }

    static func rank(_ role: ProcessRole) -> Int {
        switch role {
        case .server: 0
        case .browser: 1
        case .other: 2
        case .helper: 3
        case .mcp: 4
        case .agent: 5
        }
    }

    private struct IndexList {
        var first = -1
        var last = -1

        mutating func append(_ other: Self, links: inout [Int]) {
            guard other.first >= 0 else { return }
            if last >= 0 { links[last] = other.first }
            else { first = other.first }
            last = other.last
        }

        mutating func prepend(_ index: Int, links: inout [Int]) {
            links[index] = first
            first = index
            if last < 0 { last = index }
        }

        mutating func removeFirst(links: inout [Int]) -> Int {
            let index = first
            first = links[index]
            if first < 0 { last = -1 }
            links[index] = -1
            return index
        }
    }

    /// Collapse wrappers into their meaningful child and keep browser helpers in one tree.
    /// Traverse iteratively, then stitch group and member lists without copying subtrees.
    static func grouped(_ entries: [ProcessEntry]) -> [AttributedProcess] {
        assembleGroups(entries.sorted { $0.pid < $1.pid }, cycleOrder: entries, buildItems: true).items
    }

    private static func assembleGroups(_ entries: [ProcessEntry], cycleOrder: [ProcessEntry]?, buildItems: Bool)
        -> (items: [AttributedProcess], count: Int) {
        let byPID = Dictionary(entries.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        var children: [pid_t: [Int]] = [:]
        var rootEntries: [Int] = []
        for index in entries.indices {
            if let parent = ProcessAncestry.parent(of: entries[index], in: byPID, includeSystemRoot: true) {
                children[parent, default: []].append(index)
            } else { rootEntries.append(index) }
        }
        var visited: Set<pid_t> = []
        var preorder: [Int] = []
        var nodesByEntry = [Int](repeating: -1, count: buildItems ? entries.count : 0)
        var branches: [[Int]] = []
        var roots: Set<Int> = []
        func visit(from root: Int) {
            var pending = [(entry: root, parent: -1)]
            while let (entry, parent) = pending.popLast() {
                let pid = entries[entry].pid
                guard visited.insert(pid).inserted else { continue }
                let node = preorder.count
                preorder.append(entry)
                if buildItems { nodesByEntry[entry] = node }
                branches.append([])
                if parent >= 0 { branches[parent].append(node) }
                else { roots.insert(node) }
                for child in (children[pid] ?? []).reversed() { pending.append((child, node)) }
            }
        }
        for entry in rootEntries { visit(from: entry) }
        // Preserve every PID in malformed or cyclic parent graphs, too.
        if visited.count < byPID.count {
            let sortedIndexByPID = Dictionary(entries.indices.map { (entries[$0].pid, $0) },
                                              uniquingKeysWith: { first, _ in first })
            // The full capture begins a cycle at its lowest PID. Match that on malformed badge input.
            for entry in cycleOrder ?? entries.sorted(by: { $0.pid < $1.pid }) where !visited.contains(entry.pid) {
                visit(from: sortedIndexByPID[entry.pid]!)
            }
        }

        let roles = preorder.map { role(entries[$0]) }
        let ranks = roles.map(rank)
        let roleCount = rank(.agent) + 1
        let ordinary = [rank(.other), rank(.helper)]
        var branchGroups: [Int: [IndexList]] = [:]
        var groupLinks = [Int](repeating: -1, count: preorder.count)
        var members = [IndexList](repeating: IndexList(), count: buildItems ? preorder.count : 0)
        var memberLinks = buildItems ? groupLinks : []
        var groupCount = 0
        for node in preorder.indices.reversed() {
            var groups = [IndexList](repeating: IndexList(), count: roleCount)
            for child in branches[node] {
                let childGroups = branchGroups.removeValue(forKey: child)!
                for index in groups.indices { groups[index].append(childGroups[index], links: &groupLinks) }
            }
            let ownRole = roles[node]
            let ownRank = ranks[node]
            let best = groups.firstIndex { $0.first >= 0 }
            let onlyOrdinary = groups.indices.allSatisfy { groups[$0].first < 0 || ordinary.contains($0) }
            if let best, ownRole == .helper || (ownRole == .other && !onlyOrdinary) {
                // The first group of the best rank gets the wrapper.
                if buildItems { members[groups[best].first].prepend(node, links: &memberLinks) }
            } else {
                groupCount += 1
                if buildItems { members[node].prepend(node, links: &memberLinks) }
                if ownRole != .helper {
                    let mergeRanks = ownRole == .browser || ownRole == .mcp ? ordinary + [ownRank] : ordinary
                    // Merge matching groups in the original preorder, even across different roles.
                    while let next = mergeRanks.map({ groups[$0].first }).filter({ $0 >= 0 }).min() {
                        let group = groups[ranks[next]].removeFirst(links: &groupLinks)
                        groupCount -= 1
                        if buildItems {
                            members[node].append(members[group], links: &memberLinks)
                            members[group] = IndexList()
                        }
                    }
                }
                groups[ownRank].prepend(node, links: &groupLinks)
            }
            if !roots.contains(node) { branchGroups[node] = groups }
        }

        guard buildItems else { return ([], groupCount) }
        var result = [[AttributedProcess]](repeating: [], count: roleCount)
        for entry in entries.indices {
            let node = nodesByEntry[entry]
            guard node >= 0, members[node].first >= 0 else { continue }
            var tree: [ProcessEntry] = []
            var current = members[node].first
            while current >= 0 {
                tree.append(entries[preorder[current]])
                current = memberLinks[current]
            }
            result[ranks[node]].append(AttributedProcess(entry: entries[entry], role: roles[node], depth: 0, tree: tree))
        }
        return (result.flatMap { $0 }, groupCount)
    }

    /// Claude replaces '/' with '-'. Resolve existing directories to preserve hyphens in names;
    /// unavailable/ambiguous paths can only be reconstructed on a best-effort basis.
    static func claudeProjectPath(_ encoded: String, knownPaths: [String] = [],
                                  directoryExists: (String) -> Bool) -> String {
        if let known = knownPaths.sorted().first(where: { $0.replacingOccurrences(of: "/", with: "-") == encoded }) { return known }
        guard encoded.hasPrefix("-") else { return "" }
        let parts = encoded.dropFirst().split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        var checks = 0
        func resolve(_ start: Int, _ parent: String) -> String? {
            guard start < parts.count else { return parent }
            for end in stride(from: parts.count, through: start + 1, by: -1) {
                let component = parts[start..<end].joined(separator: "-")
                guard !component.isEmpty else { continue }
                let candidate = parent + "/" + component
                checks += 1
                guard checks <= 256 else { return nil }
                if directoryExists(candidate), let path = resolve(end, candidate) { return path }
            }
            return nil
        }
        return resolve(0, "") ?? encoded.replacingOccurrences(of: "-", with: "/")
    }

    private static let sessionFileCache = SessionFileCache(home: FileManager.default.homeDirectoryForCurrentUser)

    /// Cache paths for requested markers and recheck the Codex directory index before rediscovering.
    /// Directory changes invalidate older timestamps as evidence for stopping a daemon thread.
    final class SessionFileCache: @unchecked Sendable {
        private let home: URL
        private let lock = NSLock()
        private var paths: [AgentMarker: [String]] = [:]
        private var schedules: [AgentKind: DiscoverySchedule] = [:]
        private var codexDirectories: [String: DirectoryStamp]?
        private static let discoveryInterval: Duration = .seconds(60)
        private static let maximumMissInterval: Duration = .seconds(900)

        private struct DiscoverySchedule {
            let attempted: ContinuousClock.Instant
            let ids: Set<String>
            let missInterval: Duration
        }

        private struct DirectoryStamp: Equatable {
            let device: dev_t
            let inode: ino_t
            let modifiedSeconds: Int
            let modifiedNanoseconds: Int
            let changedSeconds: Int
            let changedNanoseconds: Int

            init?(_ path: String) {
                var info = stat()
                guard lstat(path, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { return nil }
                device = info.st_dev
                inode = info.st_ino
                modifiedSeconds = info.st_mtimespec.tv_sec
                modifiedNanoseconds = info.st_mtimespec.tv_nsec
                changedSeconds = info.st_ctimespec.tv_sec
                changedNanoseconds = info.st_ctimespec.tv_nsec
            }
        }

        init(home: URL) { self.home = home }

        func evidence(for processes: [ProcessEntry], now: ContinuousClock.Instant = .now,
                      wallTime: Date = Date(), includeProjects: Bool = true) -> SessionFileEvidence {
            let owned = processes.filter { $0.uid == getuid() }
            let wanted = Set(owned.compactMap { process -> AgentMarker? in
                guard let marker = process.agentMarker, includeProjects || marker.kind == .codex,
                      process.backgroundTaskRun == nil, !Attribution.isApplicationProcess(process),
                      !Attribution.isCodexDaemon(process) else { return nil }
                return Attribution.sessionIdentity(marker)
            })
            lock.lock()
            defer { lock.unlock() }
            let hasCodexInterest = wanted.contains { $0.kind == .codex }
            if !hasCodexInterest {
                codexDirectories = nil
                schedules[.codex] = nil
            }
            // Retain paths for every ID in the latest Codex discovery while the index is in use.
            paths = paths.filter { marker, _ in
                marker.kind == .codex ? hasCodexInterest : wanted.contains(marker) || !includeProjects
            }
            guard !wanted.isEmpty else { return SessionFileEvidence() }

            var codexDirectoriesUnchanged: Bool?
            func codexIndexIsCurrent() -> Bool {
                if let unchanged = codexDirectoriesUnchanged { return unchanged }
                let unchanged = codexDirectories?.allSatisfy { DirectoryStamp($0.key) == $0.value } ?? false
                codexDirectoriesUnchanged = unchanged
                return unchanged
            }
            var checked: [AgentKind: Set<String>] = [:]
            for (kind, directory) in [(AgentKind.codex, ".codex/sessions"), (.claude, ".claude/projects")] {
                let markers = wanted.filter { $0.kind == kind }
                guard !markers.isEmpty else { continue }
                let knownPaths = markers.filter { paths[$0] != nil }
                // Only Codex timestamps can determine whether a live thread is safe to stop.
                if kind == .claude && knownPaths.count == markers.count { continue }
                let ids = Set(markers.map(\.sessionID))
                if let previous = schedules[kind] {
                    let needsNormalInterval = (kind == .codex && !knownPaths.isEmpty) || !ids.isSubset(of: previous.ids)
                    let delay = needsNormalInterval ? Self.discoveryInterval : previous.missInterval
                    guard now >= previous.attempted.advanced(by: delay) else { continue }
                    if kind == .codex, ids.isSubset(of: previous.ids), codexIndexIsCurrent() {
                        checked[kind] = previous.ids
                        continue
                    }
                }
                let discovery = discover(ids, kind: kind, directory: directory)
                if kind == .codex {
                    paths = paths.filter { $0.key.kind != .codex }
                    codexDirectories = discovery.directories
                    codexDirectoriesUnchanged = nil
                }
                for marker in markers { paths[marker] = discovery.matches[marker.sessionID] }
                checked[kind] = ids
            }

            var newest: [AgentMarker: (path: String, modifiedAt: Date)] = [:]
            var readable: Set<AgentMarker> = []
            for marker in wanted {
                guard let candidates = paths[marker] else { continue }
                var latest: (path: String, modifiedAt: Date)?
                var allReadable = true
                for path in candidates {
                    // Create a fresh URL so no resource values from a previous scan are reused.
                    guard let values = try? URL(fileURLWithPath: path).resourceValues(
                        forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                        values.isRegularFile == true, let modified = values.contentModificationDate else {
                        allReadable = false
                        continue
                    }
                    if latest.map({ $0.modifiedAt < modified }) ?? true { latest = (path, modified) }
                }
                guard let latest else {
                    if marker.kind != .codex { paths[marker] = nil }
                    continue
                }
                readable.insert(marker)
                if marker.kind == .codex, wallTime.timeIntervalSince(latest.modifiedAt) > Attribution.codexIdleAge {
                    guard allReadable, codexIndexIsCurrent() else { continue }
                }
                newest[marker] = latest
            }

            for (kind, ids) in checked {
                let previousDelay = schedules[kind].flatMap { previous in
                    ids.isSubset(of: previous.ids) ? previous.missInterval : nil
                } ?? Self.discoveryInterval
                let hits = ids.filter { readable.contains(AgentMarker(kind: kind, sessionID: $0)) }
                let shouldBackOff = kind == .codex ? hits.isEmpty : hits.count < ids.count
                let delay = shouldBackOff ? min(Self.maximumMissInterval, previousDelay * 2) : Self.discoveryInterval
                schedules[kind] = DiscoverySchedule(attempted: now, ids: ids, missInterval: delay)
            }

            var projectPaths: [String: String] = [:]
            if newest.keys.contains(where: { $0.kind == .claude }) {
                for path in Set(owned.map(\.workingDirectory)).filter({ !$0.isEmpty }).sorted() {
                    let encoded = path.replacingOccurrences(of: "/", with: "-")
                    if projectPaths[encoded] == nil { projectPaths[encoded] = path }
                }
            }
            var result: [AgentMarker: SessionFile] = [:]
            for (marker, match) in newest {
                var project = ""
                if marker.kind == .claude {
                    let encoded = URL(fileURLWithPath: match.path).deletingLastPathComponent().lastPathComponent
                    project = projectPaths[encoded] ?? Attribution.claudeProjectPath(encoded) { path in
                        var directory: ObjCBool = false
                        return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
                    }
                    projectPaths[encoded] = project
                }
                result[marker] = SessionFile(modifiedAt: match.modifiedAt, projectPath: project)
            }
            let covered = schedules[.codex]?.ids ?? []
            let missing = wanted.filter { $0.kind == .codex && covered.contains($0.sessionID) && paths[$0] == nil }
            // A missing hit in a partial, stale or still-cooling index is indeterminate.
            let verifiedMissing = !missing.isEmpty && codexIndexIsCurrent() ? Set(missing.map(\.sessionID)) : []
            return SessionFileEvidence(files: result, verifiedMissingCodexIDs: verifiedMissing)
        }

        private func discover(_ wanted: Set<String>, kind: AgentKind, directory: String)
            -> (matches: [String: [String]], directories: [String: DirectoryStamp]?) {
            let root = home.appendingPathComponent(directory, isDirectory: true)
            var directories: [String: DirectoryStamp] = [:]
            var complete = true
            func recordDirectory(_ path: String) {
                if let stamp = DirectoryStamp(path) { directories[path] = stamp }
                else { complete = false }
            }
            if kind == .codex { recordDirectory(root.path) }
            let keys: [URLResourceKey] = kind == .codex ? [.isDirectoryKey] : []
            guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { _, _ in
                    complete = false
                    return true
                }) else { return ([:], nil) }
            var matches: [String: [String]] = [:]
            for case let url as URL in files {
                if kind == .codex {
                    guard let isDirectory = try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory else {
                        complete = false
                        continue
                    }
                    if isDirectory { recordDirectory(url.path); continue }
                }
                guard url.pathExtension == "jsonl" else { continue }
                let name = url.deletingPathExtension().lastPathComponent
                if kind == .codex {
                    // Check suffixes at hyphens against the wanted IDs, even when those IDs contain hyphens.
                    for index in name.indices where name[index] == "-" {
                        let id = String(name[name.index(after: index)...])
                        if wanted.contains(id) { matches[id, default: []].append(url.path) }
                    }
                } else if wanted.contains(name) {
                    matches[name, default: []].append(url.path)
                }
            }
            return (matches, complete ? directories : nil)
        }
    }
}

/// Captured edges require the observed parent generation to match the candidate.
struct ProcessAncestry {
    let children: [pid_t: [pid_t]]

    static func parent(of entry: ProcessEntry, in entries: [pid_t: ProcessEntry],
                       includeSystemRoot: Bool = false) -> pid_t? {
        guard includeSystemRoot || entry.parentPID > 1, let parent = entries[entry.parentPID],
              parent.uid == entry.uid else { return nil }
        switch entry.parentObservation {
        case .verified(let generation): return generation == parent.generation ? parent.pid : nil
        case .unverified: return nil
        case .notSampled: return parent.wasBorn(noLaterThan: entry) ? parent.pid : nil
        }
    }

    init(_ entries: [pid_t: ProcessEntry], includeSystemRoot: Bool = false) {
        var children: [pid_t: [pid_t]] = [:]
        for entry in entries.values {
            guard let parent = Self.parent(of: entry, in: entries, includeSystemRoot: includeSystemRoot) else { continue }
            children[parent, default: []].append(entry.pid)
        }
        self.children = children
    }

    func nearest<Value>(_ anchors: [pid_t: Value], stoppingAt boundaries: Set<pid_t> = []) -> [pid_t: Value] {
        var matches = anchors
        var visited = Set(anchors.keys)
        var pending = anchors.map { (pid: $0.key, value: $0.value) }
        while let (parent, value) = pending.popLast() {
            for child in children[parent] ?? [] where !boundaries.contains(child) && visited.insert(child).inserted {
                matches[child] = value
                pending.append((child, value))
            }
        }
        return matches
    }
}

extension ProcessService {
    static func stopOrder(_ tree: [ProcessEntry]) -> [ProcessEntry] {
        let unique = Dictionary(tree.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        let parents = unique.compactMapValues { ProcessAncestry.parent(of: $0, in: unique, includeSystemRoot: true) }
        var depths: [pid_t: Int] = [:]
        for start in unique.keys where depths[start] == nil {
            var path: [pid_t] = []
            var indices: [pid_t: Int] = [:]
            var next: pid_t? = start
            while let pid = next, depths[pid] == nil, indices[pid] == nil {
                indices[pid] = path.count
                path.append(pid)
                next = parents[pid]
            }
            var depth = next.flatMap { depths[$0] } ?? -1
            if let next, let cycleStart = indices[next] {
                // Each member could reach every other member before repeating a PID.
                let cycle = path[cycleStart...]
                depth = cycle.count - 1
                for pid in cycle { depths[pid] = depth }
                path.removeSubrange(cycleStart...)
            }
            for pid in path.reversed() {
                depth += 1
                depths[pid] = depth
            }
        }
        return unique.values.sorted {
            let left = depths[$0.pid]!, right = depths[$1.pid]!
            return left == right ? $0.pid > $1.pid : left > right
        }
    }

    static func stop(_ tree: [ProcessEntry], grace: TimeInterval = 3) async -> StopResult {
        let ordered = stopOrder(tree)
        var failed: [pid_t: String] = [:]
        var pending: [ProcessEntry] = []
        var stopped: [pid_t] = []
        var killed: [pid_t] = []
        for entry in ordered {
            do { try terminate(entry); pending.append(entry) }
            catch Failure.gone { stopped.append(entry.pid) }
            catch Failure.forbidden { failed[entry.pid] = Failure.forbidden.localizedDescription }
            catch {
                if !isAlive(entry) { stopped.append(entry.pid) }
                else { failed[entry.pid] = error.localizedDescription }
            }
        }
        let duration = grace.isFinite ? max(0, grace) : 3
        let deadline = ContinuousClock.now.advanced(by: .seconds(duration))
        while !pending.isEmpty {
            pending = pending.filter { entry in
                if isAlive(entry) { return true }
                stopped.append(entry.pid)
                return false
            }
            if pending.isEmpty || ContinuousClock.now >= deadline { break }
            // Cancellation shortens the grace period but must not leave the tree half-stopped.
            do { try await Task.sleep(for: .milliseconds(25)) } catch { break }
        }
        for entry in pending {
            do { try terminate(entry, force: true); killed.append(entry.pid) }
            catch Failure.gone { stopped.append(entry.pid) }
            catch {
                if !isAlive(entry) { stopped.append(entry.pid) }
                else { failed[entry.pid] = error.localizedDescription }
            }
        }
        return StopResult(stopped: stopped.sorted(), killed: killed.sorted(), failed: failed)
    }
}

extension ProcessEntry {
    /// Short task/application name. Positional values and arbitrary option values are never shown.
    var displayName: String { ProcessDisplayName.name(argv: argv ?? ProcessDisplayName.words(command), fallback: name) }
}

private enum ProcessDisplayName {
    static let launchers = ["npm", "npx", "pnpm", "yarn", "node", "nodejs", "bun", "bunx", "deno", "python", "python3", "ruby", "java"]
    /// Tokenize the quoted argv representation produced by ProcessService without executing a shell.
    static func words(_ command: String) -> [String] {
        var result: [String] = []
        var word = ""
        var quote: Character?
        var escaped = false
        for character in command {
            if escaped { word.append(character); escaped = false; continue }
            if character == "\\" && quote != "'" { escaped = true; continue }
            if let current = quote {
                if character == current { quote = nil } else { word.append(character) }
            } else if character == "\"" || character == "'" { quote = character }
            else if character.isWhitespace {
                if !word.isEmpty { result.append(word); word = "" }
                if result.count >= 32 { break }
            } else { word.append(character) }
        }
        if escaped { word.append("\\") }
        if !word.isEmpty { result.append(word) }
        return result
    }

    static func name(argv: [String], fallback: String) -> String {
        var arguments = Array(argv.prefix(32))
        // npm/setproctitle may flatten the whole command into argv[0]. Only unwrap known
        // launchers; a real executable path containing spaces remains one token.
        if let title = arguments.first, launchers.contains(where: { title.hasPrefix($0 + " ") }) {
            arguments = words(title) + arguments.dropFirst()
        }
        guard let executable = arguments.first else { return shortened(fallback) }
        let binary = (executable as NSString).lastPathComponent
        let lower = binary.lowercased()
        let args = Array(arguments.dropFirst())
        let label: String?
        if ["npm", "npx", "pnpm", "yarn", "bunx"].contains(lower) {
            label = runner(lower, args)
        } else if lower.hasPrefix("python") || ["node", "nodejs", "bun", "deno", "ruby", "java"].contains(lower) {
            label = interpreter(lower, args)
        } else if let app = executable.split(separator: "/").first(where: { $0.hasSuffix(".app") }) {
            label = String(app.dropLast(4))
        } else {
            label = withSubcommand(script(binary), args)
        }
        return shortened(label?.isEmpty == false ? label! : fallback)
    }

    static func shortened(_ value: String) -> String {
        let clean = value.filter { !$0.isNewline && !($0.asciiValue.map({ $0 < 32 || $0 == 127 }) ?? false) }
        return clean.count <= 32 ? clean : String(clean.prefix(31)) + "…"
    }

    /// Use package identity for generic JS entrypoints such as vite/bin/vite.js and mcp/cli.js.
    static func script(_ path: String) -> String {
        let components = path.split(separator: "/").map(String.init)
        if let index = components.lastIndex(of: "node_modules"), index + 1 < components.count {
            let package = components[index + 1]
            if package == "@playwright", index + 2 < components.count, components[index + 2] == "mcp" { return "playwright-mcp" }
            if package != ".bin" {
                if package.hasPrefix("@"), index + 2 < components.count { return packageName(components[index + 2]) }
                return packageName(package)
            }
        }
        let basename = (path as NSString).lastPathComponent
        if basename == "cli.js" || basename == "index.js" || basename == "main.js" {
            let parent = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
            if !parent.isEmpty && parent != "." { return packageName(parent) }
        }
        // Python/Ruby filenames retain their extension; JS CLI extensions add little information.
        if ["js", "mjs", "cjs", "jar"].contains((basename as NSString).pathExtension) {
            return (basename as NSString).deletingPathExtension
        }
        return packageName(basename)
    }

    static func packageName(_ value: String) -> String {
        if (value == "@playwright/mcp" || value.hasPrefix("@playwright/mcp@")) { return "playwright-mcp" }
        let unscoped = value.split(separator: "/").last.map(String.init) ?? value
        return unscoped.split(separator: "@", maxSplits: 1).first.map(String.init) ?? unscoped
    }

    static func withSubcommand(_ label: String, _ args: [String]) -> String {
        let allowed: [String: Set<String>] = [
            "next": ["dev", "start", "build"], "tsx": ["watch"],
            "vite": ["preview", "build"], "playwright": ["test", "show-report", "install"],
            "astro": ["dev", "preview", "build"], "nuxt": ["dev", "start", "build"],
            "vitest": ["run", "watch"], "webpack": ["serve", "watch"]
        ]
        if let first = args.first, allowed[label]?.contains(first) == true { return label + " " + first }
        return label
    }

    static func runner(_ binary: String, _ args: [String]) -> String? {
        var index = 0
        var package: String?
        while index < args.count {
            let arg = args[index]
            if arg == "--package" || arg == "-p" {
                guard index + 1 < args.count else { return nil }
                package = packageName(args[index + 1]); index += 2; continue
            }
            if arg.hasPrefix("--package=") { package = packageName(String(arg.dropFirst(10))); index += 1; continue }
            if ["--cache", "--prefix", "--cwd", "--registry", "--userconfig", "-C"].contains(arg) { index += 2; continue }
            if ["--", "-y", "--yes", "--no", "--silent", "--offline", "--prefer-offline", "--ignore-scripts"].contains(arg) ||
                (arg.hasPrefix("--") && arg.contains("=")) || arg == "exec" || arg == "dlx" { index += 1; continue }
            if arg.hasPrefix("-") { return package } // unknown option arity: never show its possible value
            if arg == "run" || arg == "run-script" {
                guard index + 1 < args.count else { return nil }
                // npm script names are command identities, not values of application options.
                return binary + " run " + script(args[index + 1])
            }
            let label = package ?? (arg.hasPrefix("@") ? packageName(arg) : script(arg))
            return withSubcommand(label, Array(args.dropFirst(index + 1)))
        }
        return package
    }

    static func interpreter(_ binary: String, _ args: [String]) -> String? {
        var index = 0
        while index < args.count {
            let arg = args[index]
            if ["-e", "--eval", "--print", "-p", "-c"].contains(arg) || arg.hasPrefix("--eval=") { return nil }
            if arg == "-m", binary.hasPrefix("python") {
                guard index + 1 < args.count else { return nil }
                return withSubcommand(packageName(args[index + 1]), Array(args.dropFirst(index + 2)))
            }
            if arg == "-jar", binary == "java" {
                guard index + 1 < args.count else { return nil }
                return script(args[index + 1])
            }
            if ["--env-file", "--require", "-r", "--loader", "--import", "--conditions", "--inspect-port",
                "--cwd", "--title", "--config", "-C", "-X", "-W", "-cp", "-classpath", "--class-path", "--module-path"].contains(arg) { index += 2; continue }
            if ["--", "-I", "-u", "-B", "-E", "-s", "-S", "--watch", "--no-warnings", "--enable-source-maps", "--trace-warnings", "--inspect", "--inspect-brk", "-A", "--allow-net", "--allow-read", "--allow-env"].contains(arg) ||
                (arg.hasPrefix("--") && arg.contains("=")) ||
                (binary == "java" && (arg.hasPrefix("-X") || arg.hasPrefix("-D"))) ||
                (binary == "deno" && ["run", "task"].contains(arg)) ||
                (binary == "bun" && ["run", "x"].contains(arg)) { index += 1; continue }
            if arg.hasPrefix("-") { return nil }
            return withSubcommand(script(arg), Array(args.dropFirst(index + 1)))
        }
        return nil
    }
}

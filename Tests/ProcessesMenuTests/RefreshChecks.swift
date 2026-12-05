import AppKit
import Testing
@testable import ProcessesMenu

@Suite(.serialized) @MainActor
struct RefreshChecks {
    init() { NSApplication.shared.setActivationPolicy(.prohibited) }

    private actor HeldScans {
        let holdCount: Int
        private(set) var modes: [ProcessListController.CaptureMode] = []
        var count: Int { modes.count }
        private var waiting: [CheckedContinuation<AttributedSnapshot, Never>] = []

        init(holdCount: Int = .max) { self.holdCount = holdCount }

        func capture(_ mode: ProcessListController.CaptureMode) async -> AttributedSnapshot {
            modes.append(mode)
            guard count <= holdCount else { return .empty }
            return await withCheckedContinuation { waiting.append($0) }
        }

        func complete(_ result: AttributedSnapshot) {
            waiting.removeFirst().resume(returning: result)
        }
    }

    private actor RecordedStops {
        private(set) var trees: [[pid_t]] = []

        func stop(_ tree: [ProcessEntry]) -> StopResult {
            let pids = tree.map(\.pid)
            trees.append(pids)
            return StopResult(stopped: pids, killed: [], failed: [:])
        }
    }

    private actor HeldSystemSamples {
        private(set) var count = 0
        private var waiting: [CheckedContinuation<SystemInformation, Never>] = []

        func read() async -> SystemInformation {
            count += 1
            return await withCheckedContinuation { waiting.append($0) }
        }

        func complete(cpu: Double) {
            waiting.removeFirst().resume(returning: SystemInformation(cpuPercent: cpu, memoryBytes: nil, freeDiskBytes: nil, uptime: 0))
        }
    }

    private actor SleepReads {
        private(set) var count = 0

        func read() -> SleepControl.CommandResult {
            count += 1
            return .init(status: 0, output: "")
        }
    }

    private actor HeldSleepRead {
        private var disabled = false
        private var holdNextRead = false
        private var continuation: CheckedContinuation<SleepControl.CommandResult, Never>?
        private(set) var writes: [Bool] = []
        var isHoldingRead: Bool { continuation != nil }

        init(disabled: Bool = false) { self.disabled = disabled }
        func setExternally(disabled: Bool) { self.disabled = disabled }

        func holdRead() { holdNextRead = true }

        func releaseRead() {
            let pending = continuation
            continuation = nil
            pending?.resume(returning: readResult)
        }

        private var readResult: SleepControl.CommandResult {
            .init(status: 0, output: "SleepDisabled \(disabled ? 1 : 0)")
        }

        func run(_ executable: String, _ arguments: [String]) async -> SleepControl.CommandResult {
            if executable == "/usr/bin/pmset" {
                #expect(arguments == ["-g"])
                if holdNextRead {
                    holdNextRead = false
                    return await withCheckedContinuation { continuation = $0 }
                }
                return readResult
            }
            #expect(executable == "/usr/bin/sudo" && Array(arguments.dropLast()) == ["-k", "-n", "--", "/usr/bin/pmset", "-a", "disablesleep"])
            disabled = arguments.last == "1"
            writes.append(disabled)
            return .init(status: 0, output: "")
        }
    }

    private struct TimedOut: Error {}

    /// Polls every 10 ms; generous 10 s limit so a loaded machine never fails a check that would pass.
    @MainActor
    private func waitUntil(_ predicate: () async -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<1_000 {
            if await predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Timed out waiting for fixture update", sourceLocation: sourceLocation)
        throw TimedOut()
    }

    /// Sleep verification is independent of process refreshes.
    @Test func sleepCadence() async throws {
        let reads = SleepReads()
        let sleep = SleepControl(run: { executable, arguments in
            #expect(executable == "/usr/bin/pmset" && arguments == ["-g"], "Read-only sleep fixture")
            return await reads.read()
        })
        let controller = ProcessListController(captureSnapshot: { _ in .empty }, sleepControl: sleep)
        var snapshots = 0
        var sleepUpdates = 0
        controller.onSnapshot = { _ in snapshots += 1 }
        controller.onSleepState = { _ in sleepUpdates += 1 }
        controller.startBackgroundUpdating()
        try await waitUntil { snapshots == 1 && sleepUpdates == 1 }
        #expect(!controller.isViewLoaded, "Initial badge updates keep the view unloaded")

        controller.refreshNow()
        try await waitUntil { snapshots == 2 }
        let hiddenReads = await reads.count
        #expect(hiddenReads == 1, "A process refresh does not poll the sleep setting")

        await controller.prepareSleepMenu()
        #expect(!controller.isViewLoaded && sleepUpdates == 2, "The quick menu verifies sleep without loading the popover")
        controller.startUpdating()
        try await waitUntil { sleepUpdates == 3 }
        controller.stopUpdating()
        controller.powerSourceDidChange()
        try await waitUntil { sleepUpdates == 4 }
    }

    /// Sleep checkbox queues clicks behind an in-flight read.
    @Test func sleepToggleDuringRead() async throws {
        let fixture = HeldSleepRead()
        let sleep = SleepControl(run: { await fixture.run($0, $1) })
        var idleAssertion: Bool?
        let controller = ProcessListController(captureSnapshot: { _ in .empty }, sleepControl: sleep, setIdleSleepAssertion: { idleAssertion = $0 })
        var confirmed: Bool?
        controller.onSleepState = { confirmed = $0 }
        controller.startUpdating()
        defer { controller.stopUpdating() }
        try await waitUntil { confirmed == false && controller.preventSleep.isEnabled }

        await fixture.holdRead()
        controller.powerSourceDidChange()
        try await waitUntil { await fixture.isHoldingRead }
        controller.preventSleep.performClick(nil)
        #expect(controller.preventSleep.state == .on, "The checkbox reflects the queued click immediately")
        let writesWhileReading = await fixture.writes
        #expect(writesWhileReading.isEmpty, "The setting must not change until the read finishes")
        await fixture.releaseRead()
        try await waitUntil { confirmed == true }
        let writes = await fixture.writes
        #expect(writes == [true] && idleAssertion == true && controller.preventSleep.state == .on,
                     "The queued click applies and verifies exactly once")
    }

    /// Periodic sleep verification and authoritative power-source checks.
    @Test func externalSleepChanges() async throws {
        enum AssertionFailure: Error { case temporarilyUnavailable }
        let fixture = HeldSleepRead(disabled: true)
        let sleep = SleepControl(run: { await fixture.run($0, $1) })
        var assertionHeld = false
        var releaseAttempts = 0
        let controller = ProcessListController(captureSnapshot: { _ in .empty }, sleepControl: sleep,
                                               setIdleSleepAssertion: { disabled in
            if !disabled && assertionHeld {
                releaseAttempts += 1
                if releaseAttempts == 1 { throw AssertionFailure.temporarilyUnavailable }
            }
            assertionHeld = disabled
        }, sleepVerificationInterval: 0.1)
        var confirmed: Bool?
        controller.onSleepState = { confirmed = $0 }
        controller.startBackgroundUpdating()
        try await waitUntil { confirmed == true && assertionHeld }
        await fixture.setExternally(disabled: false)
        try await waitUntil { confirmed == false && !assertionHeld }
        #expect(releaseAttempts == 2, "Verification continues while an idle-sleep assertion has not been released")
        #expect(!controller.isViewLoaded, "Independent sleep verification keeps the popover unloaded")

        let powerFixture = HeldSleepRead(disabled: true)
        let powerSleep = SleepControl(run: { await powerFixture.run($0, $1) })
        let powerController = ProcessListController(captureSnapshot: { _ in .empty }, sleepControl: powerSleep, setIdleSleepAssertion: { _ in })
        confirmed = nil
        powerController.onSleepState = { confirmed = $0 }
        powerController.startBackgroundUpdating()
        try await waitUntil { confirmed == true }
        await powerFixture.setExternally(disabled: false)
        powerController.powerSourceDidChange()
        try await waitUntil { confirmed == false }
        let writesAfterRestore = await powerFixture.writes
        #expect(writesAfterRestore.isEmpty, "Power changes must honor a setting restored externally")
        await powerFixture.setExternally(disabled: true)
        powerController.powerSourceDidChange()
        try await waitUntil { confirmed == true }
        let writesAfterEnable = await powerFixture.writes
        #expect(writesAfterEnable == [true], "Power changes may reapply the freshly read setting")
    }

    /// Forced snapshot refreshes coalesce without overlap.
    @Test func coalescing() async throws {
        let scans = HeldScans()
        let controller = ProcessListController(captureSnapshot: { await scans.capture($0) })
        var seen: [Int] = []
        controller.onSnapshot = { seen.append($0.leftoverCount) }

        controller.refreshNow()
        try await waitUntil { await scans.count == 1 }
        for _ in 0..<10 { controller.refreshNow() }
        try await Task.sleep(for: .milliseconds(50))
        let activeCount = await scans.count
        #expect(activeCount == 1, "A forced refresh must not overlap an active scan")

        await scans.complete(UIFixtures.agents)
        try await waitUntil { await scans.count == 2 }
        #expect(seen == [UIFixtures.agents.leftoverCount], "The first snapshot still publishes")
        await scans.complete(.empty)
        try await waitUntil { seen.count == 2 }
        try await Task.sleep(for: .milliseconds(50))
        let totalCount = await scans.count
        #expect(totalCount == 2 && seen.last == 0, "Forced requests coalesce into one published rerun")
    }

    /// Tasks uses badge captures and queues a full capture without resizing the panel.
    @Test func tasksCaptureMode() async throws {
        let scans = HeldScans()
        let controller = ProcessListController(captureSnapshot: { await scans.capture($0) })
        controller.selectTab(ProcessListController.tasksTab)
        controller.showCachedRows()
        defer { controller.stopUpdating() }
        let panelSize = controller.preferredContentSize

        var published = 0
        controller.onSnapshot = { _ in published += 1 }
        controller.refreshNow()
        try await waitUntil { await scans.modes == [.badge] }
        controller.selectTab(1)
        #expect(controller.preferredContentSize == panelSize, "All processes keeps the panel size while loading")
        let activeModes = await scans.modes
        #expect(activeModes == [.badge], "A tab change must not overlap a badge capture")
        await scans.complete(.empty)
        try await waitUntil { await scans.modes == [.badge, .full] }
        let processes = (91_200..<91_240).map { UIFixtures.entry(pid_t($0), "process-\($0)") }
        await scans.complete(AttributedSnapshot(liveSessions: [], leftoverSessions: [], otherServers: [], all: processes))
        try await waitUntil { published == 2 }
        #expect(controller.rows.contains { if case .process = $0 { return true }; return false },
                     "Returning to process rows immediately requests a full capture")
        #expect(controller.preferredContentSize == panelSize && controller.view.frame.size == panelSize,
                     "A full list keeps the same panel size as Tasks and the loading row")
    }

    /// A newer badge shows loading and gates stop actions until a full scan.
    @Test func badgeReadiness() async throws {
        let scans = HeldScans()
        let stops = RecordedStops()
        let controller = ProcessListController(captureSnapshot: { await scans.capture($0) }, stopProcessTree: { await stops.stop($0) })
        controller.receive(.empty)
        let full = UIFixtures.agents
        var badge = AttributedSnapshot.empty
        badge.badgeCount = full.leftoverCount
        #expect(badge.leftoverCount > 0)
        var published = 0
        controller.onSnapshot = { _ in published += 1 }

        controller.refreshNow()
        try await waitUntil { await scans.modes == [.badge] }
        await scans.complete(badge)
        try await waitUntil { published == 1 }
        controller.showCachedRows()
        defer { controller.stopUpdating() }
        func isLoading() -> Bool {
            guard controller.rows.count == 1, case .message("Loading processes…") = controller.rows[0] else { return false }
            return true
        }
        #expect(isLoading(), "A positive badge supersedes the cached empty full result")
        controller.refreshNow()
        try await waitUntil { await scans.modes == [.badge, .full] }
        #expect(isLoading(), "Do not show cached process controls while waiting for full rows")
        await scans.complete(full)
        try await waitUntil { published == 2 }
        #expect(controller.rows.contains { if case .leftovers = $0 { return true }; return false },
                     "Leftover rows and controls become available after the full result")

        controller.stopUpdating()
        controller.refreshNow()
        try await waitUntil { await scans.modes == [.badge, .full, .badge] }
        await scans.complete(badge)
        try await waitUntil { published == 3 }
        controller.showCachedRows()
        #expect(isLoading(), "Even an unchanged badge count cannot vouch for cached process identities")
        controller.stopItems(full.leftoverSessions.flatMap(\.processes))
        try await Task.sleep(for: .milliseconds(30))
        let requestedStops = await stops.trees
        #expect(requestedStops.isEmpty, "An action captured from old rows cannot stop processes after a newer badge")
    }

    /// Stop All revalidates after confirmation and excludes active, uncertain, recycled and new processes.
    @Test func confirmedStops() async throws {
        let root = UIFixtures.entry(91_100, "still-leftover")
        let child = UIFixtures.entry(91_101, "confirmed-child", parent: root.pid)
        let oldBirth = UIFixtures.entry(91_102, "reused-pid", minutes: 25, parent: root.pid)
        let newBirth = UIFixtures.entry(oldBirth.pid, "replacement", minutes: 1, parent: root.pid)
        let newChild = UIFixtures.entry(91_103, "unconfirmed-child", parent: root.pid)
        let resumed = UIFixtures.item(UIFixtures.entry(91_104, "resumed-session"), role: .server)
        let newLeftover = UIFixtures.item(UIFixtures.entry(91_105, "unconfirmed-leftover"), role: .server)
        let uncertain = UIFixtures.item(UIFixtures.entry(91_106, "detached-session"), role: .server)
        let before = UIFixtures.item(root, role: .server, children: [child, oldBirth])
        let after = UIFixtures.item(root, role: .server, children: [child, newBirth, newChild])
        let stale = AttributedSnapshot(liveSessions: [], leftoverSessions: [
            UIFixtures.session("confirmed", .codex, "fixture", minutes: 30, state: .ended, items: [before, resumed, uncertain])
        ], otherServers: [], all: [])
        let fresh = AttributedSnapshot(liveSessions: [
            UIFixtures.session("resumed", .codex, "fixture", minutes: 30, items: [resumed])
        ], leftoverSessions: [
            UIFixtures.session("confirmed", .codex, "fixture", minutes: 30, state: .ended, items: [after, newLeftover]),
            UIFixtures.session("detached", .codex, "fixture", minutes: 30, state: .unverified, items: [uncertain])
        ], otherServers: [], all: [])
        let scans = HeldScans(holdCount: 2)
        let stops = RecordedStops()
        let controller = ProcessListController(captureSnapshot: { await scans.capture($0) }, stopProcessTree: { await stops.stop($0) })
        controller.refreshNow()
        try await waitUntil { await scans.count == 1 }
        controller.stopConfirmedLeftovers([before, resumed, uncertain])
        try await Task.sleep(for: .milliseconds(30))
        let countBeforeCompletion = await scans.count
        #expect(countBeforeCompletion == 1, "Validation must wait for the scan that predates confirmation")
        await scans.complete(stale)
        try await waitUntil { await scans.count == 2 }
        let stopsBeforeRevalidation = await stops.trees
        #expect(stopsBeforeRevalidation.isEmpty, "The old snapshot must never authorize a stop")
        await scans.complete(fresh)
        try await waitUntil { await stops.trees.count == 1 }
        let trees = await stops.trees
        #expect(trees == [[root.pid, child.pid]], "Only confirmed process births that are still eligible can be stopped")
        controller.showCachedRows()
        controller.receive(AttributedSnapshot(liveSessions: [], leftoverSessions: [fresh.leftoverSessions[1]],
                                               otherServers: [], all: []))
        #expect(controller.rows.contains { if case .leftovers(1, false) = $0 { return true }; return false },
                     "An uncertain leftover stays visible without a Stop All action")
    }

    /// Identical and filtered snapshots preserve cells; changed and inserted rows update locally.
    @Test func rowUpdates() throws {
        let identities = (1...2500).map { ProcessRow.Identity.process(pid_t($0)) }
        #expect(ProcessListController.rowChanges(from: identities, to: Array(identities.reversed())) == nil,
                     "A broad RSS reorder must skip the structural diff")
        let insertedAtFront: [ProcessRow.Identity] = [.process(2501)] + identities
        #expect(ProcessListController.rowChanges(from: identities, to: insertedAtFront)?.count == 1,
                     "Shifting every index by one still preserves rows")
        let movedEarlier = [identities[20]] + Array(identities[..<20]) + Array(identities[21...])
        #expect(ProcessListController.rowChanges(from: identities, to: movedEarlier)?.count == 2,
                     "Moving one row within a large snapshot still preserves its neighbors")

        let grouped = identities.prefix(100).flatMap { [ProcessRow.Identity.gap, $0] }
        var newGroup = grouped
        newGroup.insert(contentsOf: [.gap, .process(2501)], at: 40)
        #expect(ProcessListController.rowChanges(from: grouped, to: newGroup)?.count == 2,
                     "Repeated section gaps still allow a local insertion in a large table")

        let first = UIFixtures.entry(91_110, "unchanged", memory: 64)
        var second = UIFixtures.entry(91_111, "changes", memory: 8)
        func snapshot(_ entries: [ProcessEntry]) -> AttributedSnapshot {
            AttributedSnapshot(liveSessions: [], leftoverSessions: [], otherServers: [], all: entries)
        }
        let controller = ProcessListController()
        controller.selectTab(1)
        controller.receive(snapshot([first, second]))
        controller.showCachedRows()
        let window = NSWindow(contentViewController: controller)
        window.setContentSize(controller.preferredContentSize)
        controller.view.layoutSubtreeIfNeeded()
        controller.table.layoutSubtreeIfNeeded()
        let table = controller.table
        let stable = try #require(table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? ProcessCell)
        controller.receive(snapshot([first, second]))
        #expect(table.view(atColumn: 0, row: 0, makeIfNecessary: true) === stable, "An identical snapshot keeps the displayed cell")

        second.residentBytes = 16 * 1_048_576
        controller.receive(snapshot([first, second]))
        let updated = try #require(table.view(atColumn: 0, row: 1, makeIfNecessary: true) as? ProcessCell)
        #expect(updated.memoryLabel.stringValue == "16 MB", "A changed row receives its new value")
        #expect(table.view(atColumn: 0, row: 0, makeIfNecessary: true) === stable, "Updating one row must preserve its unchanged neighbor")

        let inserted = UIFixtures.entry(91_112, "new-high-rss", memory: 96)
        controller.receive(snapshot([first, second, inserted]))
        #expect(table.numberOfRows == 3 && table.view(atColumn: 0, row: 1, makeIfNecessary: true) === stable,
                     "An insertion keeps existing rows even when their indexes move")

        controller.setQuery("fixture-no-matches")
        let message = table.view(atColumn: 0, row: 0, makeIfNecessary: true)
        controller.receive(snapshot([second]))
        #expect(message != nil && table.view(atColumn: 0, row: 0, makeIfNecessary: true) === message,
                     "Changes outside the search results leave the visible message in place")
        #expect(!window.isVisible)
    }

    /// Quick menu and popover share samples, coalesce reopen and skip hidden footer updates.
    @Test func systemSampleCoalescing() async throws {
        let samples = HeldSystemSamples()
        let sleep = SleepControl(run: { _, _ in .init(status: 0, output: "") })
        let controller = ProcessListController(captureSnapshot: { _ in .empty }, sleepControl: sleep, sampleSystem: { await samples.read() })
        let label = try #require(controller.systemSummary.subviews.compactMap { $0 as? NSTextField }.first)
        controller.startUpdating()
        defer { controller.stopUpdating() }
        try await waitUntil { await samples.count == 1 }
        controller.stopUpdating()
        let menuJoiningPopover = controller.systemSample()
        for _ in 0..<5 {
            controller.stopUpdating()
            controller.startUpdating()
            controller.refreshNow()
        }
        try await Task.sleep(for: .milliseconds(30))
        let activeCount = await samples.count
        #expect(activeCount == 1, "Reopening and opening the menu must join the outstanding system sample")
        await samples.complete(cpu: 11)
        let menuInformation = await menuJoiningPopover.value
        #expect(menuInformation.cpuPercent == 11, "The quick menu receives the same sample as the popover")
        try await waitUntil { await samples.count == 2 }
        #expect(label.stringValue.contains("11 %"))
        controller.refreshNow()
        controller.stopUpdating()
        await samples.complete(cpu: 99)
        try await Task.sleep(for: .milliseconds(30))
        let countWhileClosed = await samples.count
        #expect(countWhileClosed == 2 && label.stringValue.contains("11 %"), "Closing drops the queued sample and leaves the footer alone")
        let menuSample = controller.systemSample()
        try await waitUntil { await samples.count == 3 }
        controller.startUpdating()
        try await Task.sleep(for: .milliseconds(30))
        let countWithOpenPopover = await samples.count
        #expect(countWithOpenPopover == 3, "Opening the popover joins an in-flight quick menu sample")
        await samples.complete(cpu: 44)
        let menuOnlyInformation = await menuSample.value
        #expect(menuOnlyInformation.cpuPercent == 44)
        try await waitUntil { label.stringValue.contains("44 %") }
    }

    /// Search focus is manual and clears on tab switches and reopen.
    @Test func searchFocus() {
        let sleep = SleepControl(run: { _, _ in .init(status: 0, output: "") })
        let controller = ProcessListController(captureSnapshot: { _ in .empty }, sleepControl: sleep, sampleSystem: {
            SystemInformation(cpuPercent: nil, memoryBytes: nil, freeDiskBytes: nil, uptime: 0)
        })
        let window = NSWindow(contentViewController: controller)
        controller.startUpdating()
        #expect(controller.search.currentEditor() == nil, "Opening the panel must not focus search")

        controller.setQuery("fixture")
        #expect(window.makeFirstResponder(controller.search) && controller.search.currentEditor() != nil,
                     "Search still accepts manual focus")
        controller.selectTab(1)
        #expect(controller.search.currentEditor() == nil && controller.search.stringValue == "fixture",
                     "Switching tabs releases search focus and preserves the query")

        #expect(window.makeFirstResponder(controller.search) && controller.search.currentEditor() != nil)
        controller.stopUpdating()
        controller.startUpdating()
        #expect(controller.search.currentEditor() == nil, "Reopening the panel clears previous search focus")
        controller.stopUpdating()
        #expect(!window.isVisible)
    }

    /// All-processes refresh after stop with pointer over table, offscreen.
    @Test func stopWithPointerOverTable() async throws {
        let app = NSApplication.shared
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        defer { if child.isRunning { child.terminate() }; child.waitUntilExit() }

        let controller = ProcessListController(sleepControl: SleepControl(run: { _, _ in .init(status: 0, output: "") }))
        let window = NSWindow(contentViewController: controller)
        controller.selectTab(1)
        controller.setQuery(String(child.processIdentifier))
        controller.startUpdating()
        defer { controller.stopUpdating() }

        func representedChild() -> AttributedProcess? {
            controller.rows.compactMap { row -> AttributedProcess? in
                if case .process(let item, _, _) = row, item.id == child.processIdentifier { return item }
                return nil
            }.first
        }
        for _ in 0..<80 {
            if representedChild() != nil { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        try #require(representedChild() != nil, "Child must appear in all processes")
        window.setContentSize(controller.preferredContentSize)
        controller.view.layoutSubtreeIfNeeded()
        let mouse = NSEvent.mouseLocation
        let visible = controller.table.visibleRect
        let center = controller.table.convert(NSPoint(x: visible.midX, y: visible.midY), to: nil)
        let origin = window.convertPoint(toScreen: center)
        window.setFrameOrigin(NSPoint(x: window.frame.minX + mouse.x - origin.x, y: window.frame.minY + mouse.y - origin.y))
        try #require(controller.table.visibleRect.contains(controller.table.convert(window.mouseLocationOutsideOfEventStream, from: nil)),
                      "Regression check requires a pointer over the table")
        let cell = try #require(controller.tableView(controller.table, viewFor: controller.table.tableColumns.first, row: 0) as? ProcessCell)
        cell.onStop?()
        for _ in 0..<100 {
            if representedChild() == nil { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        #expect(representedChild() == nil, "Stopped process must disappear while pointer remains over table")
        #expect(!window.isVisible && app.windows.allSatisfy { !$0.isVisible }, "Checks must never show windows")
        withExtendedLifetime(window) {}
    }
}

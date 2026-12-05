import AppKit
import Testing
@testable import ProcessesMenu

@MainActor
private final class GridOverlay: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        let colors: [NSColor] = [.systemPink, .systemYellow, .systemCyan, .systemPurple, .systemPink]
        for (index, x) in [CGFloat(12), 28, 42, 62, bounds.width - 12].enumerated() {
            colors[index].withAlphaComponent(0.8).setStroke()
            let line = NSBezierPath()
            line.lineWidth = 0.5
            line.move(to: NSPoint(x: x, y: 0))
            line.line(to: NSPoint(x: x, y: bounds.height))
            line.stroke()
        }
    }
}

@MainActor
private final class SpacingOverlay: NSView {
    let gaps: [NSRect]
    init(frame: NSRect, gaps: [NSRect]) { self.gaps = gaps; super.init(frame: frame) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        for gap in gaps {
            NSColor.systemPink.withAlphaComponent(0.22).setFill()
            gap.fill()
            ("4 pt" as NSString).draw(at: NSPoint(x: 2, y: gap.minY - 3), withAttributes: [.font: NSFont.systemFont(ofSize: 7), .foregroundColor: NSColor.systemPink])
        }
    }
}

/// Offscreen renders of the process list, written as PNGs to `screenshotDirectory`. No window is ever shown.
@Suite(.serialized) @MainActor
struct ScreenshotUIChecks {
    init() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        try FileManager.default.createDirectory(atPath: screenshotDirectory, withIntermediateDirectories: true)
    }

    private static func cache(_ view: NSView, name: String, rect: NSRect? = nil) throws {
        let area = rect ?? view.bounds
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: area), "No bitmap")
        view.appearance?.performAsCurrentDrawingAppearance { view.cacheDisplay(in: area, to: bitmap) }
        let png = try #require(bitmap.representation(using: .png, properties: [:]), "No PNG")
        try png.write(to: URL(fileURLWithPath: screenshotDirectory).appendingPathComponent(name + ".png"))
    }

    // Each call corresponds to one former "PASS: offscreen <name> → <dir>/<name>.png" line; the agents-dark render also
    // covers the former "PNG name/link baseline delta" and "grid 12/28/42/62/548" lines.
    private static func render(_ name: String, snapshot: AttributedSnapshot, dark: Bool = true, query: String = "", all: Bool = false, expandedPID: pid_t? = nil, hoverPID: pid_t? = nil, grid: Bool = false, fullCommand: Bool = false) throws {
        let output = screenshotDirectory
        let controller = ProcessListController()
        let window = NSWindow(contentViewController: controller)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        controller.view.appearance = window.appearance
        controller.receive(snapshot)
        controller.showCachedRows()
        controller.systemSummary.update(SystemInformation(cpuPercent: 23, memoryBytes: 10_737_418_240,
                                                          freeDiskBytes: 137_438_953_472, uptime: 98_040))
        controller.selectTab(all ? 1 : 0)
        controller.setQuery(query)
        if let expandedPID { controller.toggleProcess(expandedPID) }
        if fullCommand {
            let index = try #require(controller.rows.firstIndex { if case .details = $0 { return true }; return false })
            let cell = try #require(controller.tableView(controller.table, viewFor: nil, row: index))
            try #require(cell.subviews.compactMap { $0 as? NSButton }.first { $0.title == "Show all" }).performClick(nil)
        }
        window.setContentSize(controller.preferredContentSize)
        controller.view.layoutSubtreeIfNeeded()
        controller.table.layoutSubtreeIfNeeded()
        if let hoverPID, let row = controller.rows.firstIndex(where: { if case .process(let item, _, _) = $0 { return item.id == hoverPID }; return false }) {
            let cell = try #require(controller.table.view(atColumn: 0, row: row, makeIfNecessary: true) as? ProcessCell)
            cell.setHoveredForCheck(true)
            #expect(cell.memoryLabel.isHidden && !cell.stop.isHidden, "Hover must replace memory with Stop")
        }
        var overlay: NSView?
        if grid {
            let lines = GridOverlay(frame: controller.view.bounds)
            controller.view.addSubview(lines)
            overlay = lines
        }
        if name == "session-spacing" {
            let gaps = controller.rows.indices.compactMap { index -> NSRect? in
                guard case .gap = controller.rows[index] else { return nil }
                return controller.table.convert(controller.table.rect(ofRow: index), to: controller.view)
            }
            let lines = SpacingOverlay(frame: controller.view.bounds, gaps: gaps)
            controller.view.addSubview(lines)
            overlay = lines
        }
        controller.view.displayIfNeeded()
        try cache(controller.view, name: name)
        if name == "agents-dark" {
            let total = controller.rows.reduce(CGFloat.zero) { $0 + $1.height }
            try cache(controller.view, name: "agents-dark-crop", rect: NSRect(x: 0, y: controller.view.bounds.height - 300, width: 560, height: 214))
            let pixels = try #require(NSBitmapImageRep(data: try Data(contentsOf: URL(fileURLWithPath: output).appendingPathComponent(name + ".png"))))
            func glyphBottom(in rect: NSRect, blue: Bool) throws -> Int {
                let scale = CGFloat(pixels.pixelsWide) / controller.view.bounds.width
                let top = Int(floor((controller.view.bounds.height - rect.maxY) * scale))
                let bottom = Int(ceil((controller.view.bounds.height - rect.minY) * scale))
                var result: Int?
                for y in max(0, top)..<min(pixels.pixelsHigh, bottom) {
                    for x in max(0, Int(rect.minX * scale))..<min(pixels.pixelsWide, Int(ceil(rect.maxX * scale))) {
                        guard let color = pixels.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                        let r = color.redComponent, g = color.greenComponent, b = color.blueComponent
                        let ink = blue ? b > 0.7 && r < 0.5 && g > 0.2 : min(r, g, b) > 0.7 && max(r, g, b) - min(r, g, b) < 0.05
                        if ink { result = y }
                    }
                }
                return try #require(result, "Expected rendered glyph pixels")
            }
            for row in controller.rows.indices where row > 0 {
                if case .gap = controller.rows[row] {
                    let previous = controller.table.rect(ofRow: row - 1)
                    let next = controller.table.rect(ofRow: row + 1)
                    #expect(abs(next.minY - previous.maxY - 4) < 0.01, "Session groups must have exactly 4pt between row bounds")
                }
                if case .process = controller.rows[row] { #expect(controller.table.rect(ofRow: row).height == 24) }
            }
            var baselineChecks = 0
            for row in controller.rows.indices {
                guard let cell = controller.table.view(atColumn: 0, row: row, makeIfNecessary: true) else { continue }
                cell.layoutSubtreeIfNeeded()
                if let header = cell as? SessionHeaderCell {
                    #expect(abs(header.chevron.convert(header.chevron.bounds, to: controller.view).minX - 12) < 0.1)
                    #expect(abs(header.convert(header.dot.frame.origin, to: controller.view).x - 28) < 0.1)
                    #expect(abs(header.convert(header.titleLabel.frame.origin, to: controller.view).x - 42) < 0.1)
                    if !header.mcpLabel.stringValue.isEmpty { #expect(abs(header.convert(header.mcpLabel.frame, to: controller.view).maxX - 548) < 0.1) }
                }
                if let process = cell as? ProcessCell {
                    #expect(abs(process.convert(process.icon.frame.origin, to: controller.view).x - 42) < 0.1)
                    #expect(abs(process.convert(process.nameLabel.frame.origin, to: controller.view).x - 62) < 0.1)
                    #expect(abs(process.convert(process.memoryLabel.frame, to: controller.view).maxX - 548) < 0.1)
                    #expect(abs(process.convert(process.stop.frame, to: controller.view).maxX - 548) < 0.1)
                    if process.nameLabel.stringValue == "vite" {
                        let nameBottom = try glyphBottom(in: process.nameLabel.convert(process.nameLabel.bounds, to: controller.view), blue: false)
                        for port in process.subviews.compactMap({ $0 as? PortButton }) {
                            let portBottom = try glyphBottom(in: port.convert(port.bounds, to: controller.view), blue: true)
                            #expect(abs(nameBottom - portBottom) <= 1, "Rendered port digits and process name must share the baseline within one pixel")
                            baselineChecks += 1
                        }
                    }
                    #expect(process.subviews.compactMap { $0 as? NSTextField }.count == 2, "Process rows must not repeat session metadata")
                }
            }
            #expect(baselineChecks > 0, "The fixture renders a vite row with a port link for the baseline check")
            let lastRow = controller.rows.count - 1
            let lastRowRect = controller.table.rect(ofRow: lastRow)
            #expect(!controller.table.visibleRect.contains(lastRowRect), "The six-session fixture extends below the compact viewport")
            controller.table.scrollRowToVisible(lastRow)
            #expect(controller.table.visibleRect.contains(lastRowRect), "The last row remains reachable by scrolling")
            let scrollView = try #require(controller.table.enclosingScrollView)
            print("grid 12/28/42/62/548; content \(total)pt / \(scrollView.contentSize.height)pt; window \(controller.preferredContentSize.height)pt")
        }
        if name == "process-expanded-dark" {
            let detail = try #require(controller.rows.firstIndex { if case .details = $0 { return true }; return false })
            let cell = try #require(controller.table.view(atColumn: 0, row: detail, makeIfNecessary: true))
            cell.layoutSubtreeIfNeeded()
            let buttons = cell.subviews.compactMap { $0 as? NSButton }.filter { !$0.isHidden }
            let bordered = buttons.filter(\.isBordered).sorted { $0.frame.minX < $1.frame.minX }
            for pair in zip(bordered, bordered.dropFirst()) { #expect(pair.1.frame.minX - pair.0.frame.maxX >= 7.5, "Inline buttons need at least 8pt gaps") }
            #expect(try #require(bordered.last).frame.maxX == 548)
            let rect = cell.convert(cell.bounds, to: controller.view)
            try cache(controller.view, name: "process-expanded-crop", rect: rect)
        }
        let checkbox = controller.preventSleep
        #expect(controller.view.bounds.contains(controller.systemSummary.frame))
        #expect(controller.systemSummary.frame.maxY < checkbox.frame.minY,
                "System summary must stay in the footer below sleep controls")
        let summaryLabel = try #require(controller.systemSummary.subviews.compactMap { $0 as? NSTextField }.first)
        let statusLabel = try #require(controller.view.subviews.compactMap { $0 as? NSTextField }.first {
            $0.stringValue.hasPrefix("Sessions:") || $0.stringValue.hasPrefix("Processes:")
        })
        #expect(statusLabel.frame.minY >= controller.systemSummary.frame.maxY + 2,
                "Process status must be above the CPU summary in the footer")
        #expect(summaryLabel.intrinsicContentSize.width <= controller.systemSummary.bounds.width,
                "System summary must fit alongside the Quit button")
        #expect(checkbox.title == "Keep Mac awake with the lid closed")
        #expect(controller.view.bounds.contains(checkbox.frame), "Sleep checkbox must fit the popover")
        #expect(checkbox.frame.maxY <= (try #require(controller.table.enclosingScrollView)).frame.minY,
                "Sleep checkbox must stay below process list")
        overlay?.removeFromSuperview()
        #expect(!window.isVisible && controller.view.bounds.size == ProcessListController.panelSize)
        print("offscreen \(name) → \(output)/\(name).png")
        withExtendedLifetime(window) {}
    }

    private static func expectNoVisibleWindows() {
        #expect(NSApplication.shared.windows.allSatisfy { !$0.isVisible }, "No windows may be shown")
    }

    nonisolated static let fixtureRenders = ["agents-dark", "agents-light", "session-collapsed-expanded", "process-expanded-dark",
                                 "hover-stop", "empty-dark", "grid-check", "session-spacing", "all-processes"]

    /// Offscreen <name> → <dir>/<name>.png for each fixture render; agents-dark also checks the PNG name/link
    /// baseline delta and the 12/28/42/62/548 grid with content and window heights.
    @Test(arguments: fixtureRenders)
    func offscreenFixtureRender(_ name: String) throws {
        let fixture = UIFixtures.agents
        switch name {
        case "agents-light": try Self.render(name, snapshot: fixture, dark: false)
        case "process-expanded-dark": try Self.render(name, snapshot: fixture, query: "8000", expandedPID: 91_001)
        case "hover-stop": try Self.render(name, snapshot: fixture, hoverPID: 91_001)
        case "empty-dark": try Self.render(name, snapshot: .empty)
        case "grid-check": try Self.render(name, snapshot: fixture, grid: true)
        case "all-processes": try Self.render(name, snapshot: fixture, all: true)
        default: try Self.render(name, snapshot: fixture)
        }
        Self.expectNoVisibleWindows()
    }

    /// Offscreen real-dark → <dir>/real-dark.png from a live capture of this Mac's processes.
    @Test func offscreenRealSnapshotRender() async throws {
        let real = await Task.detached(priority: .utility) { Attribution.snapshot() }.value
        try Self.render("real-dark", snapshot: real)
        Self.expectNoVisibleWindows()
    }

    /// Long commands: bounded collapsed preview, Show all, scrolling details; offscreen command-preview-dark and
    /// command-full-dark renders.
    @Test func longCommandPreviewAndShowAll() throws {
        var longEntry = UIFixtures.entry(91_020, "vite", ports: ["8000"], cwd: "/fixture/project")
        longEntry.command = "/fixture/bin/vite " + Array(repeating: "--fixture-option=long-value", count: 64).joined(separator: " ")
        let longItem = UIFixtures.item(longEntry, role: .server)
        let longSession = UIFixtures.session("long-command", .codex, "project", minutes: 1, items: [longItem])
        let longSnapshot = AttributedSnapshot(liveSessions: [longSession], leftoverSessions: [], otherServers: [], all: [longEntry])
        let longController = ProcessListController()
        _ = longController.view
        longController.receive(longSnapshot)
        longController.showCachedRows()
        longController.toggleProcess(longEntry.pid)
        let detailRow = try #require(longController.rows.firstIndex { if case .details = $0 { return true }; return false })
        let detail = try #require(longController.tableView(longController.table, viewFor: nil, row: detailRow) as? InlineDetailsCell)
        let command = try #require(detail.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue.hasPrefix("/fixture/bin/vite") })
        #expect(command.isSelectable && command.maximumNumberOfLines == 3
                && command.stringValue.unicodeScalars.count <= 512 && longEntry.command.hasPrefix(command.stringValue),
                "The collapsed line layout receives a bounded prefix of even a long command")
        let showAll = try #require(detail.subviews.compactMap { $0 as? NSButton }.first { $0.title == "Show all" })
        #expect(!showAll.isHidden)
        let initialHeight = longController.rows[detailRow].height
        showAll.performClick(nil)
        #expect(longController.rows[detailRow].height > initialHeight, "Show all expands the full command inline")
        let expanded = try #require(longController.tableView(longController.table, viewFor: nil, row: detailRow) as? InlineDetailsCell)
        #expect(expanded.subviews.compactMap { $0 as? NSTextField }.contains { $0.stringValue == longEntry.command },
                "Show all still lays out the complete, selectable command")
        longController.view.layoutSubtreeIfNeeded()
        let scrollHeight = try #require(longController.table.enclosingScrollView).contentSize.height
        #expect(longController.rows.reduce(CGFloat.zero) { $0 + $1.height } > scrollHeight,
                "Long details scroll inside the panel")
        try Self.render("command-preview-dark", snapshot: longSnapshot, expandedPID: 91_020)
        try Self.render("command-full-dark", snapshot: longSnapshot, expandedPID: 91_020, fullCommand: true)
        Self.expectNoVisibleWindows()
    }

    /// Persistent session disclosure, one inline process, search and content sizing.
    @Test func disclosureSearchAndContentSizing() throws {
        let fixture = UIFixtures.agents
        let controller = ProcessListController()
        _ = controller.view
        var badgeCount: Int?
        controller.onSnapshot = { badgeCount = $0.leftoverCount }
        controller.receive(fixture)
        #expect(badgeCount == fixture.leftoverCount && controller.rows.isEmpty && controller.table.numberOfRows == 0,
                "A hidden loaded view publishes the badge without building table rows")
        controller.showCachedRows()
        func sessionRow(_ id: String) throws -> Int {
            try #require(controller.rows.firstIndex { if case .session(let session, _, _, _) = $0 { return session.id == id }; return false })
        }
        func processIDs() -> Set<pid_t> {
            Set(controller.rows.compactMap { if case .process(let item, _, _) = $0 { return item.id }; return nil })
        }
        #expect(processIDs().contains(91_011), "Expanded significant sessions include MCP")
        #expect(!processIDs().contains(91_004), "MCP-only session is collapsed by default")
        let defaults = ProcessListController()
        _ = defaults.view
        defaults.receive(fixture)
        defaults.showCachedRows()
        let original = try #require(fixture.liveSessions.first { $0.id == "live-vite" })
        let nowEmpty = AgentSession(id: original.id, kind: original.kind, sessionID: original.sessionID, agentPID: original.agentPID, projectPath: original.projectPath, startedSeconds: original.startedSeconds, state: original.state, processes: [])
        defaults.receive(AttributedSnapshot(liveSessions: [nowEmpty], leftoverSessions: [], otherServers: [], all: []))
        #expect(defaults.rows.contains { if case .session(let session, let expanded, _, _) = $0 { return session.id == original.id && !expanded }; return false },
                "Automatic disclosure follows the current session when the user has made no choice")
        let quiet = try #require(fixture.liveSessions.first { $0.id == "live-codex" })
        let nowLeftover = AgentSession(id: quiet.id, kind: quiet.kind, sessionID: quiet.sessionID, agentPID: nil, projectPath: quiet.projectPath,
                                       startedSeconds: quiet.startedSeconds, state: .ended, processes: quiet.processes)
        defaults.receive(AttributedSnapshot(liveSessions: [quiet], leftoverSessions: [], otherServers: [], all: []))
        defaults.receive(AttributedSnapshot(liveSessions: [], leftoverSessions: [nowLeftover], otherServers: [], all: []))
        #expect(defaults.rows.contains { if case .session(let session, true, true, _) = $0 { return session.id == quiet.id }; return false },
                "A previously auto-collapsed session expands when it becomes a leftover")
        controller.activateRow(try sessionRow("live-codex"))
        #expect(processIDs().contains(91_004))
        let emptyRow = try sessionRow("live-empty")
        let emptyRows = controller.rows.count
        controller.activateRow(emptyRow)
        #expect(controller.rows.count == emptyRows, "Sessions without tasks do not toggle")
        let emptyCell = try #require(controller.tableView(controller.table, viewFor: nil, row: emptyRow) as? SessionHeaderCell)
        #expect(emptyCell.chevron.isHidden, "Sessions without tasks have no disclosure chevron")
        controller.receive(fixture)
        #expect(processIDs().contains(91_004), "Expansion must survive snapshots")
        controller.activateRow(try sessionRow("live-vite"))
        controller.receive(fixture)
        #expect(!processIDs().contains(91_010), "Explicit collapse must survive snapshots")
        let otherIndex = try #require(controller.rows.firstIndex { if case .other = $0 { return true }; return false })
        controller.activateRow(otherIndex)
        controller.receive(fixture)
        #expect(processIDs().contains(91_006), "Other servers disclosure survives refresh")
        controller.toggleProcess(91_001)
        controller.toggleProcess(91_015)
        #expect(controller.rows.filter { if case .details = $0 { return true }; return false }.count == 1, "Only one process may expand")
        for (query, expected) in [("8000", [91_001]), ("91015", [91_015]), ("figma-mcp", [91_012]), ("8080", [91_006])] {
            controller.setQuery(query)
            #expect(processIDs() == Set(expected.map { pid_t($0) }), "Search must reveal matching processes even in collapsed sessions")
        }
        controller.setQuery("figma-mcp")
        controller.activateRow(try sessionRow("live-vite"))
        #expect(processIDs().isEmpty, "Search headers still respond to collapse")
        controller.receive(fixture)
        #expect(processIDs().isEmpty, "Search collapse survives refresh")
        controller.setQuery("")
        #expect(!processIDs().contains(91_010), "Search disclosure must not overwrite ordinary disclosure")

        let agentsSize = controller.preferredContentSize
        controller.selectTab(1)
        #expect(controller.preferredContentSize == agentsSize, "Switching from Agents to All processes keeps the panel size")
        controller.setQuery("sessions-online-third/frontend")
        #expect(processIDs() == [91_001, 91_002], "All processes retains session project context")
        controller.setQuery("no-such-fixture")
        #expect(processIDs().isEmpty)
        #expect(controller.preferredContentSize == agentsSize, "Filtering to an empty list keeps the panel size")
        controller.setQuery("")
        controller.stopUpdating()
        controller.receive(.empty)
        #expect(badgeCount == 0 && !processIDs().isEmpty, "A closed popover keeps its rows until reopened")
        controller.showCachedRows()
        #expect(processIDs().isEmpty, "Reopening renders the latest cached snapshot synchronously")
        controller.selectTab(0)
        controller.receive(fixture)
        #expect(processIDs().contains(91_010) && !processIDs().contains(91_004),
                "Disappeared sessions revert to default disclosure if they return")
        controller.setQuery("figma-mcp")
        controller.activateRow(try sessionRow("live-vite"))
        #expect(processIDs().isEmpty)
        controller.stopUpdating()
        controller.receive(.empty)
        controller.receive(fixture)
        controller.showCachedRows()
        #expect(processIDs() == [91_012], "Search overrides are pruned even while the popover is closed")
        Self.expectNoVisibleWindows()
    }
}

import AppKit

@main
enum RefreshChecks {
    private actor HeldScans {
        private(set) var count = 0
        private var waiting: [CheckedContinuation<AttributedSnapshot, Never>] = []

        func capture() async -> AttributedSnapshot {
            count += 1
            return await withCheckedContinuation { waiting.append($0) }
        }

        func complete(_ result: AttributedSnapshot) {
            waiting.removeFirst().resume(returning: result)
        }
    }

    @MainActor
    private static func waitUntil(_ predicate: () async -> Bool) async throws {
        for _ in 0..<100 {
            if await predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        preconditionFailure("Timed out waiting for fixture snapshot")
    }

    @MainActor
    private static func checkCoalescing() async throws {
        let scans = HeldScans()
        let controller = ProcessListController(captureSnapshot: { await scans.capture() })
        var seen: [Int] = []
        controller.onSnapshot = { seen.append($0.leftoverCount) }

        controller.refreshNow()
        try await waitUntil { await scans.count == 1 }
        for _ in 0..<10 { controller.refreshNow() }
        try await Task.sleep(for: .milliseconds(50))
        let activeCount = await scans.count
        precondition(activeCount == 1, "A forced refresh must not overlap an active scan")

        await scans.complete(UIFixtures.agents)
        try await waitUntil { await scans.count == 2 }
        precondition(seen == [UIFixtures.agents.leftoverCount], "The first snapshot still publishes")
        await scans.complete(.empty)
        try await waitUntil { seen.count == 2 }
        try await Task.sleep(for: .milliseconds(50))
        let totalCount = await scans.count
        precondition(totalCount == 2 && seen.last == 0, "Forced requests coalesce into one published rerun")
        print("PASS: forced snapshot refreshes coalesce without overlap")
    }

    @MainActor
    static func main() async throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        try await checkCoalescing()
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        defer { if child.isRunning { child.terminate() }; child.waitUntilExit() }

        let controller = ProcessListController()
        let window = NSWindow(contentViewController: controller)
        controller.selectTab(1)
        controller.setQuery(String(child.processIdentifier))
        controller.view.layoutSubtreeIfNeeded()
        let mouse = NSEvent.mouseLocation
        let center = controller.table.convert(NSPoint(x: 150, y: 80), to: nil)
        let origin = window.convertPoint(toScreen: center)
        window.setFrameOrigin(NSPoint(x: window.frame.minX + mouse.x - origin.x, y: window.frame.minY + mouse.y - origin.y))
        controller.startUpdating()
        defer { controller.stopUpdating() }

        func representedChild() -> AttributedProcess? {
            controller.rows.compactMap { row -> AttributedProcess? in
                if case .process(let item, _) = row, item.id == child.processIdentifier { return item }
                return nil
            }.first
        }
        for _ in 0..<80 {
            if representedChild() != nil { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        precondition(representedChild() != nil, "Child must appear in all processes")
        precondition(controller.table.visibleRect.contains(controller.table.convert(window.mouseLocationOutsideOfEventStream, from: nil)),
                     "Regression check requires a pointer over the table")
        let cell = controller.tableView(controller.table, viewFor: controller.table.tableColumns.first, row: 0) as! ProcessCell
        cell.onStop?()
        for _ in 0..<100 {
            if representedChild() == nil { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        precondition(representedChild() == nil, "Stopped process must disappear while pointer remains over table")
        precondition(!window.isVisible && app.windows.allSatisfy { !$0.isVisible }, "Checks must never show windows")
        print("PASS: all-processes refresh after stop with pointer over table, offscreen")
        withExtendedLifetime(window) {}
    }
}

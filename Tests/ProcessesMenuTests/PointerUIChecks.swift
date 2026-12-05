import AppKit
import Testing
@testable import ProcessesMenu

@Suite(.serialized) @MainActor
struct PointerUIChecks {
    @MainActor
    private final class ObservedHoverCell: HoverCell {
        private(set) var changes = 0
        override func hoverChanged() { changes += 1 }
    }

    /// Checkbox cursor after enable/disable, both tab selections, pointer exit.
    @Test func checkboxCursorTabsAndPointerExit() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let controller = ProcessListController()
        let window = NSWindow(contentViewController: controller)
        controller.view.layoutSubtreeIfNeeded()
        let maybeEvent = NSEvent.mouseEvent(with: .mouseMoved, location: .zero,
                                      modifierFlags: [], timestamp: 0,
                                      windowNumber: window.windowNumber, context: nil,
                                      eventNumber: 0, clickCount: 0, pressure: 0)
        let event = try #require(maybeEvent)
        let checkbox = controller.preventSleep
        checkbox.updateTrackingAreas()
        #expect(checkbox.trackingAreas.contains { $0.options.contains(.cursorUpdate) })
        for enabled in [false, true, false, true] {
            checkbox.isEnabled = enabled
            NSCursor.arrow.set()
            checkbox.cursorUpdate(with: event)
            #expect(NSCursor.current == (enabled ? .pointingHand : .arrow),
                         "Checkbox cursor must reflect enabled state")
        }
        for state: NSControl.StateValue in [.off, .on] {
            checkbox.state = state
            checkbox.cell?.setNextState()
            #expect(checkbox.state == state, "AppKit must leave the sleep checkbox state to its action")
        }
        for selected in [0, 1] {
            controller.tabs.selectedSegment = selected
            controller.tabs.updateTrackingAreas()
            #expect(controller.tabs.trackingAreas.contains { $0.options.contains(.cursorUpdate) })
            NSCursor.arrow.set()
            controller.tabs.cursorUpdate(with: event)
            #expect(NSCursor.current == .pointingHand,
                         "Tab hover cursor must not depend on the selected tab")
        }
        controller.tabs.mouseExited(with: event)
        #expect(NSCursor.current == .arrow)
        let hover = ObservedHoverCell()
        hover.setHoveredForCheck(true)
        hover.updateTrackingAreas()
        hover.updateTrackingAreas()
        #expect(hover.changes == 1, "Rebuilding tracking areas for a stationary pointer leaves the hover state alone")
        hover.setHoveredForCheck(false)
        #expect(hover.changes == 2, "A hover transition still updates the cell")
        #expect(!window.isVisible)
    }
}

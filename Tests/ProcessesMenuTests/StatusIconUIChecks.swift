import AppKit
import Testing
@testable import ProcessesMenu

@MainActor
private final class CountingStatusButton: NSButton {
    var imageWrites = 0
    var titleWrites = 0
    override var image: NSImage? {
        didSet { imageWrites += 1 }
    }
    override var attributedTitle: NSAttributedString {
        didSet { titleWrites += 1 }
    }
}

@Suite(.serialized) @MainActor
struct StatusIconUIChecks {
    /// Status icon alignment, size and placement remain stable across repeated sleep toggles.
    @Test func iconStableAcrossSleepToggles() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        for color in [NSColor.black, .white, .systemOrange] {
            let plain = try #require(StatusIcon.make(color: color, sleepDisabled: false))
            let marked = try #require(StatusIcon.make(color: color, sleepDisabled: true))
            #expect(plain.size == marked.size, "Sleep indicator must not resize the status icon")
            #expect(plain.alignmentRect == marked.alignmentRect,
                    "Sleep indicator must preserve layout alignment, including the baseline")
            for title in ["", " 2", " 12"] {
                let button = NSButton()
                button.imagePosition = .imageLeading
                button.attributedTitle = NSAttributedString(string: title, attributes: [.font: NSFont.menuBarFont(ofSize: 0)])
                button.image = plain
                let originalSize = button.fittingSize
                let cell = try #require(button.cell)
                let originalRect = cell.imageRect(forBounds: NSRect(x: 0, y: 0, width: 64, height: 24))
                for image in [marked, plain, marked, plain] {
                    button.image = image
                    #expect(button.fittingSize == originalSize, "Repeated toggles must preserve the menu button size")
                    #expect(cell.imageRect(forBounds: NSRect(x: 0, y: 0, width: 64, height: 24)) == originalRect,
                            "Repeated toggles must preserve image placement")
                }
            }
        }
        let directory = try makeTemporaryDirectory("processes-status-icon")
        defer { try? FileManager.default.removeItem(at: directory) }
        let isolatedStore = TaskStore(directory: directory)
        let appDelegate = AppDelegate(store: isolatedStore)
        let button = CountingStatusButton()
        let failed = AppDelegate.ButtonState(dark: false, leftoverCount: 0, sleepDisabled: nil, taskFailed: true)
        appDelegate.renderButton(button, state: failed, failedTaskNames: ["First report", "Second report"])
        let imageWrites = button.imageWrites, titleWrites = button.titleWrites
        appDelegate.renderButton(button, state: failed, failedTaskNames: ["Second report"])
        appDelegate.renderButton(button, state: failed, failedTaskNames: ["Second report"])
        #expect(button.toolTip?.contains("Task failed: Second report") == true
                && button.toolTip?.contains("First report") == false && button.accessibilityLabel() == button.toolTip,
                "failed task names and accessibility label update while the failure dot stays on")
        #expect(button.imageWrites == imageWrites && button.titleWrites == titleWrites,
                "tooltip-only changes never redraw the image or title")
    }
}

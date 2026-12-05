import Foundation
import Testing

/// Records a failed expectation with a computed message, attributed to the caller's line.
func expect(_ condition: Bool, _ message: @autoclosure () -> String = "",
            sourceLocation: SourceLocation = #_sourceLocation) {
    if !condition { Issue.record(Comment(rawValue: message()), sourceLocation: sourceLocation) }
}

/// A fresh directory for one test, removed by the caller with `try? FileManager.default.removeItem(at:)`.
func makeTemporaryDirectory(_ prefix: String = "processes-tests") throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(prefix + "-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Where UI checks write their screenshots: `PROCESSES_SCREENSHOT_DIR`, or the historical default.
var screenshotDirectory: String {
    ProcessInfo.processInfo.environment["PROCESSES_SCREENSHOT_DIR"] ?? "/tmp/processes-ui-04"
}

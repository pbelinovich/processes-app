import Foundation
import Darwin

/// Files under ~/Library/Application Support/Processes: tasks.json (definitions), state.json (runtime)
/// and Logs/<task id>/<start>-<run>.log. Directories are 0700, files 0600, writes are atomic.
struct TaskStore: Sendable {
    let directory: URL

    static var standard: TaskStore {
        // Development runs can point elsewhere so checks never touch the real task list.
        if let override = ProcessInfo.processInfo.environment["PROCESSES_SUPPORT_DIR"], override.hasPrefix("/") {
            return TaskStore(directory: URL(fileURLWithPath: override, isDirectory: true))
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return TaskStore(directory: base.appendingPathComponent("Processes", isDirectory: true))
    }

    var configURL: URL { directory.appendingPathComponent("tasks.json") }
    var stateURL: URL { directory.appendingPathComponent("state.json") }
    var logsURL: URL { directory.appendingPathComponent("Logs", isDirectory: true) }
    func logDirectory(_ taskID: String) -> URL { logsURL.appendingPathComponent(Self.safeComponent(taskID), isDirectory: true) }

    static let logsPerTask = 50

    enum LoadResult: Equatable {
        case loaded(TaskConfig)
        case missing
        /// The original file stays in place; a copy is kept next to it.
        case broken(message: String, backup: String?)
    }

    func loadConfig() -> LoadResult {
        guard let data = try? Data(contentsOf: configURL) else {
            return FileManager.default.fileExists(atPath: configURL.path)
                ? .broken(message: "Could not read tasks.json.", backup: nil) : .missing
        }
        do {
            let config = try Self.decoder.decode(TaskConfig.self, from: data)
            guard config.version == 1 else { throw Failure.unsupportedVersion(config.version) }
            let ids = config.tasks.map(\.id)
            guard Set(ids).count == ids.count else { throw Failure.duplicateIDs }
            guard config.tasks.allSatisfy({ $0.schedule.isValid }) else { throw Failure.invalidSchedule }
            return .loaded(config)
        } catch {
            return .broken(message: "tasks.json is damaged: \(Self.describe(error))", backup: backup(configURL))
        }
    }

    /// A damaged state file is backed up and replaced by an empty one: without history the scheduler
    /// re-anchors at the current time, which can delay a run but never repeats one.
    func loadState() -> (TaskStateFile, warning: String?) {
        guard let data = try? Data(contentsOf: stateURL) else { return (TaskStateFile(), nil) }
        if let state = try? Self.decoder.decode(TaskStateFile.self, from: data), state.version == 1 { return (state, nil) }
        let copy = backup(stateURL)
        return (TaskStateFile(), "state.json was damaged and was reset" + (copy.map { "; a copy is at \($0)" } ?? "") + ".")
    }

    func save(_ config: TaskConfig) throws { try write(Self.encoder.encode(config), to: configURL) }

    /// Read-modify-write of tasks.json under an exclusive lock shared by the app and the command line,
    /// so concurrent edits never overwrite each other. Refuses to touch a damaged file.
    func modify(_ change: (inout TaskConfig) throws -> Void) throws -> TaskConfig {
        try prepareDirectory(directory)
        let fd = open(directory.appendingPathComponent(".tasks.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { flock(fd, LOCK_UN); close(fd) }
        while flock(fd, LOCK_EX) != 0 { guard errno == EINTR else { throw POSIXError(.init(rawValue: errno) ?? .EIO) } }
        var config: TaskConfig
        switch loadConfig() {
        case .loaded(let loaded): config = loaded
        case .missing: config = TaskConfig()
        case .broken(let message, _): throw Failure.damaged(message)
        }
        try change(&config)
        try save(config)
        return config
    }
    func save(_ state: TaskStateFile) throws { try write(Self.encoder.encode(state), to: stateURL) }

    func prepareDirectory(_ url: URL) throws { try Self.prepareDirectory(url) }

    static func prepareDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // An existing directory keeps its old mode unless tightened explicitly.
        guard chmod(url.path, 0o700) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EPERM) }
    }

    /// temp file (0600, O_EXCL) → fsync → rename: readers see either the old or the new file, never a partial one.
    func write(_ data: Data, to url: URL) throws {
        try prepareDirectory(url.deletingLastPathComponent())
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        var failure: Int32 = 0
        data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if written < 0 { if errno == EINTR { continue }; failure = errno; return }
                offset += written
            }
        }
        if failure == 0 && fsync(fd) != 0 { failure = errno }
        close(fd)
        if failure == 0 && rename(temporary.path, url.path) != 0 { failure = errno }
        if failure != 0 {
            unlink(temporary.path)
            throw POSIXError(.init(rawValue: failure) ?? .EIO)
        }
    }

    /// Keeps the newest `logsPerTask` logs, never touching `keep`.
    func pruneLogs(_ taskID: String, keep: Set<String> = []) {
        let directory = logDirectory(taskID)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        // Names start with a sortable timestamp.
        let logs = names.filter { $0.hasSuffix(".log") }.sorted()
        for name in logs.dropLast(Self.logsPerTask) {
            let path = directory.appendingPathComponent(name).path
            if !keep.contains(path) { unlink(path) }
        }
    }

    func removeLogs(_ taskID: String) {
        try? FileManager.default.removeItem(at: logDirectory(taskID))
    }

    private func backup(_ url: URL) -> String? {
        let stamp = Self.stampFormatter.string(from: Date())
        let copy = url.deletingLastPathComponent().appendingPathComponent("\(url.lastPathComponent).damaged-\(stamp)")
        guard let data = try? Data(contentsOf: url), (try? write(data, to: copy)) != nil else { return nil }
        return copy.path
    }

    static func safeComponent(_ value: String) -> String {
        let allowed = value.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == "-" ? Character($0) : "_" }
        return String(allowed.prefix(64))
    }

    static func describe(_ error: Error) -> String {
        switch error {
        case DecodingError.dataCorrupted(let context): return context.debugDescription
        case DecodingError.keyNotFound(let key, _): return "missing field “\(key.stringValue)”"
        case DecodingError.typeMismatch(_, let context), DecodingError.valueNotFound(_, let context):
            return "wrong value at \(context.codingPath.map(\.stringValue).joined(separator: "."))"
        default: return error.localizedDescription
        }
    }

    enum Failure: LocalizedError {
        case unsupportedVersion(Int), duplicateIDs, invalidSchedule, damaged(String)
        var errorDescription: String? {
            switch self {
            case .unsupportedVersion(let version): "unsupported version \(version)"
            case .duplicateIDs: "two tasks share an id"
            case .invalidSchedule: "a task has an invalid schedule"
            case .damaged(let message): message + " Fix or reset it in the app first."
            }
        }
    }

    static let stampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970 // exact: slots are compared for equality after reload
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }()
}

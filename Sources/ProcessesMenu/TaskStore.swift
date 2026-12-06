import Foundation
import Darwin
import CryptoKit

/// Files under ~/Library/Application Support/Processes: tasks.json (definitions), state.json (runtime)
/// and Logs/<task generation>/<start>-<run>.log. Directories are 0700, files 0600, writes are atomic.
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
    var notificationScope: String { directory.resolvingSymlinksInPath().standardizedFileURL.path }
    private var schedulerLockURL: URL { directory.appendingPathComponent(".scheduler.lock") }

    /// How long a launching scheduler keeps retrying a contended lock. A CLI probe (`hasScheduler`)
    /// holds a shared lock for microseconds; only a scheduler holds it for longer than this.
    static let schedulerLockPatience: Duration = .milliseconds(1500)

    /// The caller keeps the descriptor open for the scheduler's entire lifetime. nil means another
    /// scheduler kept the lock for the whole `patience` interval.
    func acquireSchedulerLock(patience: Duration = TaskStore.schedulerLockPatience) throws -> Int32? {
        try prepareDirectory(directory)
        let fd = open(schedulerLockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let deadline = ContinuousClock.now.advanced(by: patience)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let failure = errno
            if failure == EINTR { continue }
            if failure == EWOULDBLOCK, ContinuousClock.now < deadline {
                // A probe's brief shared lock must never make a launching app quit.
                Thread.sleep(forTimeInterval: 0.02)
                continue
            }
            close(fd)
            if failure == EWOULDBLOCK { return nil }
            throw POSIXError(.init(rawValue: failure) ?? .EIO)
        }
        return fd
    }

    /// Read-only probe: a running scheduler holds the exclusive lock for its lifetime.
    /// The shared lock is held only for the probe itself; a launching scheduler retries past it.
    var hasScheduler: Bool {
        let fd = open(schedulerLockURL.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        while flock(fd, LOCK_SH | LOCK_NB) != 0 {
            if errno == EINTR { continue }
            return errno == EWOULDBLOCK
        }
        return false
    }

    var logsURL: URL { directory.appendingPathComponent("Logs", isDirectory: true) }
    func logDirectory(_ taskID: String, creationID: UUID? = nil) -> URL {
        // The full digest fits within NAME_MAX and the key is longer than any legacy key.
        // Normalize just as Swift String equality does for canonically equivalent Unicode ids.
        let key = Self.digest(Data(taskID.precomposedStringWithCanonicalMapping.utf8))
        let generation = creationID.map { "-\($0.uuidString)" } ?? ""
        return logsURL.appendingPathComponent("task-\(key)\(generation)", isDirectory: true)
    }

    /// Matches the run history: older logs have no row to open them from.
    static let logsPerTask = TaskRuntimeState.historyLimit

    struct ConfigStamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int
    }

    var configStamp: ConfigStamp? {
        var info = stat()
        guard stat(configURL.path, &info) == 0 else { return nil }
        return ConfigStamp(device: info.st_dev, inode: info.st_ino, size: info.st_size,
                           modifiedSeconds: info.st_mtimespec.tv_sec, modifiedNanoseconds: info.st_mtimespec.tv_nsec,
                           changedSeconds: info.st_ctimespec.tv_sec, changedNanoseconds: info.st_ctimespec.tv_nsec)
    }

    /// Atomic replacement changes the parent's entries. Watching the file itself would
    /// leave the source attached to the old inode after the first replacement.
    func watchConfigDirectory(on queue: DispatchQueue, change: @escaping @Sendable () -> Void) -> DispatchSourceFileSystemObject? {
        let fd = open(directory.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: queue)
        source.setEventHandler(handler: change)
        source.setRegistrationHandler(handler: change)
        source.setCancelHandler { close(fd) }
        source.resume()
        return source
    }

    enum LoadResult: Equatable {
        case loaded(TaskConfig)
        case missing
        /// The original file stays in place; a copy is kept next to it.
        case broken(message: String, backup: String?)
    }

    /// `readOnly` callers (the CLI's list and run requests) never write a backup copy.
    func loadConfig(readOnly: Bool = false) -> LoadResult {
        let data: Data
        do {
            guard let snapshot = try read(configURL) else { return .missing }
            data = snapshot
        } catch {
            return .broken(message: "Could not read tasks.json: \(error.localizedDescription)", backup: nil)
        }
        do {
            return .loaded(try decodeConfig(data))
        } catch {
            return .broken(message: "tasks.json is damaged: \(Self.describe(error))", backup: readOnly ? nil : backup(data, of: configURL))
        }
    }

    private func decodeConfig(_ data: Data) throws -> TaskConfig {
        let config = try Self.decoder.decode(TaskConfig.self, from: data)
        guard config.version == 1 else { throw Failure.unsupportedVersion(config.version) }
        let ids = config.tasks.map(\.id)
        guard ids.allSatisfy({ !$0.isEmpty }) else { throw Failure.emptyID }
        guard Set(ids).count == ids.count else { throw Failure.duplicateIDs }
        guard config.tasks.allSatisfy({ $0.schedule.isValid }) else { throw Failure.invalidSchedule }
        guard config.tasks.allSatisfy({ $0.scheduleRevision?.effectiveAt.isTaskTimestamp != false }) else { throw Failure.invalidSchedule }
        guard !config.tasks.contains(where: \.hasEmbeddedNUL) else { throw Failure.embeddedNUL }
        return config
    }

    func resetBrokenConfig(backup expectedBackup: String?, lockTimeout: Duration? = nil) throws {
        try withConfigLock(timeout: lockTimeout) {
            guard let data = try read(configURL),
                  (try? decodeConfig(data)) == nil else { throw Failure.unsafeReset }
            let copy = backupURL(for: data, of: configURL)
            guard copy.path == expectedBackup, verifiedBackup(copy, matches: data) else { throw Failure.unsafeReset }
            try save(TaskConfig())
        }
    }

    struct LoadedState {
        var file: TaskStateFile
        var warning: String? = nil
        var recovery: StateRecovery = .none
    }

    enum StateRecovery {
        case none
        case records(Set<String>)
        case wholeFile

        func needsSafeAnchor(_ id: String) -> Bool {
            switch self {
            case .none: false
            case .records(let ids): ids.contains(id)
            case .wholeFile: true
            }
        }
    }

    /// Valid runtimes and individual runs survive damage elsewhere in the snapshot.
    /// `readOnly` recovers in memory without writing the verified copy the scheduler requires.
    func loadState(now: Date = Date(), readOnly: Bool = false) throws -> LoadedState {
        let data: Data
        do {
            guard let snapshot = try read(stateURL) else { return LoadedState(file: TaskStateFile()) }
            data = snapshot
        } catch {
            throw Failure.unreadableState(error.localizedDescription)
        }
        if var state = try? Self.decoder.decode(TaskStateFile.self, from: data), state.version == 1,
           state.tasks.values.allSatisfy(\.hasValidValues) {
            // A file written with a larger limit shrinks on the next save.
            for id in state.tasks.keys { state.tasks[id]!.history = Array(state.tasks[id]!.history.suffix(TaskRuntimeState.historyLimit)) }
            return LoadedState(file: state)
        }

        let copy: String?
        if readOnly {
            copy = nil
        } else {
            guard let verified = backup(data, of: stateURL) else {
                throw Failure.unreadableState("the damaged snapshot could not be backed up and verified")
            }
            copy = verified
        }
        if let envelope = try? Self.decoder.decode(StateVersion.self, from: data), envelope.version != 1 {
            throw Failure.unreadableState("unsupported version \(envelope.version)")
        }
        if let recovered = try? Self.decoder.decode(RecoveredState.self, from: data) {
            let anchor = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970))
            let tasks = recovered.tasks.compactMapValues { $0.value?.runtime(fallbackAnchor: anchor) }
            let affected = recovered.tasks.filter { $0.value.value?.needsSafeAnchor != false }
            return LoadedState(file: TaskStateFile(tasks: tasks),
                               warning: "state.json was damaged. Invalid records were " + (copy.map { "repaired or set aside in \($0)." } ?? "skipped."),
                               recovery: .records(Set(affected.keys)))
        }
        return LoadedState(file: TaskStateFile(), warning: copy.map { "state.json was damaged and was reset. A copy is at \($0)." } ?? "state.json is damaged.",
                           recovery: .wholeFile)
    }

    private struct StateVersion: Decodable { let version: Int }

    private struct RecoveredState: Decodable {
        let tasks: [String: DecodableRecord<RecoveredRuntime>]

        private enum CodingKeys: String, CodingKey { case tasks }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            tasks = try container.decode([String: DecodableRecord<RecoveredRuntime>].self, forKey: .tasks)
        }
    }

    /// Consume a single object so a malformed field or history entry cannot fail its siblings.
    private struct DecodableRecord<Value: Decodable>: Decodable {
        let value: Value?

        init(from decoder: Decoder) throws {
            value = try? decoder.singleValueContainer().decode(Value.self)
        }
    }

    private struct RecoveredRuntime: Decodable {
        let anchor: Date?
        let lastDueAt: Date?
        let lastStartedAt: Date?
        let current: CurrentRun?
        let history: [RunRecord]
        let scheduleRevisionID: UUID?
        let creationID: UUID?
        let pendingRetry: PendingRetry?
        let needsSafeAnchor: Bool

        private enum CodingKeys: String, CodingKey {
            case anchor, lastDueAt, lastStartedAt, current, history, scheduleRevisionID, creationID, pendingRetry
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            func timestamp(_ key: CodingKeys) -> Date? {
                guard let date = try? container.decode(Date.self, forKey: key), date.isTaskTimestamp else { return nil }
                return date
            }
            func hasValue(_ key: CodingKeys) -> Bool {
                container.contains(key) && (try? container.decodeNil(forKey: key)) != true
            }
            lastDueAt = timestamp(.lastDueAt)
            lastStartedAt = timestamp(.lastStartedAt)
            let claim = try? container.decode(CurrentRun.self, forKey: .current)
            current = claim?.hasValidTimestamps == true ? claim : nil
            // A missing watermark or claim may represent consumed slots. Do not replay those slots.
            if (hasValue(.lastDueAt) && lastDueAt == nil) || (hasValue(.current) && current == nil) {
                anchor = nil
            } else {
                anchor = timestamp(.anchor)
            }
            let records = try? container.decode([DecodableRecord<RunRecord>].self, forKey: .history)
            history = Array((records ?? []).compactMap(\.value).filter(\.hasValidValues).suffix(TaskRuntimeState.historyLimit))
            scheduleRevisionID = try? container.decode(UUID.self, forKey: .scheduleRevisionID)
            creationID = try? container.decode(UUID.self, forKey: .creationID)
            // A damaged retry is dropped: it never stands for a consumed slot.
            pendingRetry = (try? container.decode(PendingRetry.self, forKey: .pendingRetry)).flatMap { $0.isValid ? $0 : nil }
            needsSafeAnchor = anchor == nil || (hasValue(.scheduleRevisionID) && scheduleRevisionID == nil) ||
                (hasValue(.creationID) && creationID == nil)
        }

        func runtime(fallbackAnchor: Date) -> TaskRuntimeState {
            TaskRuntimeState(anchor: anchor ?? fallbackAnchor, lastDueAt: lastDueAt, lastStartedAt: lastStartedAt,
                             current: current, history: history, scheduleRevisionID: scheduleRevisionID, creationID: creationID,
                             pendingRetry: pendingRetry)
        }
    }

    private func read(_ url: URL, followSymlinks: Bool = true) throws -> Data? {
        let flags = O_RDONLY | O_CLOEXEC | O_NONBLOCK
        let fd = open(url.path, followSymlinks ? flags : flags | O_NOFOLLOW)
        if fd < 0 {
            let failure = errno
            if failure == ENOENT { return nil }
            throw POSIXError(.init(rawValue: failure) ?? .EIO)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw Failure.notRegularFile }
        return try handle.readToEnd() ?? Data()
    }

    func save(_ config: TaskConfig) throws { try write(Self.encoder.encode(config), to: configURL) }

    private func withConfigLock<T>(timeout: Duration?, _ action: () throws -> T) throws -> T {
        try prepareDirectory(directory)
        let fd = open(directory.appendingPathComponent(".tasks.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { flock(fd, LOCK_UN); close(fd) }
        let deadline = timeout.map { ContinuousClock.now.advanced(by: $0) }
        while flock(fd, deadline == nil ? LOCK_EX : LOCK_EX | LOCK_NB) != 0 {
            let failure = errno
            if let deadline, failure == EWOULDBLOCK || failure == EINTR {
                let remaining = ContinuousClock.now.duration(to: deadline)
                guard remaining > .zero else { throw Failure.configLockTimedOut }
                // flock has no timed API. Poll on the worker up to the caller's deadline.
                let pause = min(remaining, .milliseconds(20)).components
                Thread.sleep(forTimeInterval: Double(pause.seconds) + Double(pause.attoseconds) / 1e18)
            } else if failure != EINTR {
                throw POSIXError(.init(rawValue: failure) ?? .EIO)
            }
        }
        return try action()
    }

    /// Read-modify-write of tasks.json under the same lock used for reset.
    func modify(now: () -> Date = Date.init, lockTimeout: Duration? = nil,
                _ change: (inout TaskConfig) throws -> Void) throws -> TaskConfig {
        try withConfigLock(timeout: lockTimeout) { try modifyLocked(now: now, change) }
    }

    /// Read and authorize suspension release under the config writers' lock if it is free.
    /// The caller must finish PID persistence before entering and keep the release step short.
    func tryWithConfigForLaunch(_ release: (TaskConfig) -> Void) throws -> Bool {
        do {
            try withConfigLock(timeout: .zero) {
                let config = try read(configURL).map(decodeConfig) ?? TaskConfig()
                release(config)
            }
            return true
        } catch Failure.configLockTimedOut {
            return false
        }
    }

    private func modifyLocked(now: () -> Date, _ change: (inout TaskConfig) throws -> Void) throws -> TaskConfig {
        var config: TaskConfig
        switch loadConfig() {
        case .loaded(let loaded): config = loaded
        case .missing: config = TaskConfig()
        case .broken(let message, _): throw Failure.damaged(message)
        }
        let previous = Dictionary(uniqueKeysWithValues: config.tasks.map { ($0.id, $0) })
        try change(&config)
        let effectiveAt = Date(timeIntervalSince1970: floor(now().timeIntervalSince1970))
        for index in config.tasks.indices {
            let task = config.tasks[index]
            let old = previous[task.id]
            config.tasks[index].creationID = old == nil ? UUID() : old?.creationID
            if let old, old.schedule == task.schedule, old.enabled || !task.enabled {
                config.tasks[index].scheduleRevision = old.scheduleRevision
            } else {
                config.tasks[index].scheduleRevision = TaskScheduleRevision(effectiveAt: effectiveAt)
            }
        }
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
    func write(_ data: Data, to url: URL, replaceExisting: Bool = true) throws {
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
        if failure == 0 {
            let renamed = replaceExisting ? rename(temporary.path, url.path)
                : renamex_np(temporary.path, url.path, UInt32(RENAME_EXCL))
            if renamed != 0 { failure = errno }
        }
        if failure != 0 {
            unlink(temporary.path)
            throw POSIXError(.init(rawValue: failure) ?? .EIO)
        }
    }

    struct LogPreview: Sendable {
        let available: Bool
        var lines: [String] = []
    }

    /// Reads only the bounded tail of a regular run log. A live log only needs availability.
    func previewLog(at path: String, lines: Int?) -> LogPreview {
        let unavailable = LogPreview(available: false)
        guard !path.containsNUL else { return unavailable }
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return unavailable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return unavailable }
        guard let lines else { return LogPreview(available: true) }
        let cap = 8192
        let truncated = info.st_size > cap
        do {
            if truncated { try handle.seek(toOffset: UInt64(info.st_size - off_t(cap))) }
            let data = try handle.read(upToCount: cap) ?? Data()
            let text = String(decoding: data, as: UTF8.self)
            let tail = text.split(separator: "\n").dropFirst(truncated ? 1 : 0).filter { !$0.hasPrefix("# ") }
                .map { line -> String in
                    let parts = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: false)
                    guard parts.count == 4, parts[0].count == 10 else { return String(line) }
                    return String(parts[1].prefix(8)) + (parts[2] == "err" ? " ! " : "   ") + parts[3]
                }
            return LogPreview(available: true, lines: Array(tail.suffix(lines)))
        } catch {
            return unavailable
        }
    }

    func runLogURL(taskID: String, creationID: UUID?, runID: String, startedAt: Date) -> URL {
        let stamp = Self.stampFormatter.string(from: startedAt)
        return logDirectory(taskID, creationID: creationID).appendingPathComponent("\(stamp)-\(runID).log")
    }

    /// Keeps the newest `logsPerTask` logs by absolute start time, protecting any active log.
    func pruneLogs(_ taskID: String, creationID: UUID? = nil, keep: Set<String> = []) {
        let directory = logDirectory(taskID, creationID: creationID)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        let logs = names.filter { $0.hasSuffix(".log") }.map { directory.appendingPathComponent($0) }
        let candidates = logs.filter { !keep.contains($0.path) }
        let limit = max(0, Self.logsPerTask - (logs.count - candidates.count))
        guard candidates.count > limit else { return }
        let dated = candidates.map { (url: $0, start: Self.logStart($0)) }
        let oldestFirst = dated.sorted { left, right in
            left.start == right.start ? left.url.lastPathComponent < right.url.lastPathComponent : left.start < right.start
        }
        for log in oldestFirst.dropLast(limit) { unlink(log.url.path) }
    }

    private static func logStart(_ url: URL) -> Date {
        let name = url.lastPathComponent
        let stamp = String(name.prefix(20))
        if stamp.hasSuffix("Z"), name.dropFirst(20).first == Character("-"),
           let utc = stampFormatter.date(from: stamp) { return utc }
        // Legacy names were local wall time. The file birth survives appends and renames.
        return (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
    }

    func removeLogs(_ taskID: String, creationID: UUID? = nil) {
        guard !taskID.isEmpty else { return }
        try? FileManager.default.removeItem(at: logDirectory(taskID, creationID: creationID))
    }

    /// The former ID-only directory may contain several generations. Move only logs
    /// whose ownership is established by a matching current claim or history entry.
    func migrateGenerationLogs(for task: TaskDefinition, state: inout TaskStateFile) {
        guard let generation = task.creationID, var runtime = state.tasks[task.id],
              runtime.creationID == generation else { return }
        updateRecordedLogPaths(in: &runtime, from: logDirectory(task.id),
                               to: logDirectory(task.id, creationID: generation))
        state.tasks[task.id] = runtime
    }

    func migrateLogs(for ids: Set<String>, otherIDs: Set<String> = [], state: inout TaskStateFile) {
        let owners = Dictionary(grouping: ids.union(otherIDs).union(state.tasks.keys)) {
            Self.legacyOwnershipKey(Self.legacyLogKey($0))
        }
        for id in ids {
            let key = Self.legacyLogKey(id)
            let ownershipKey = Self.legacyOwnershipKey(key)
            var runtime = state.tasks[id]
            migrateLogs(for: id, oldKey: key, ownershipKey: ownershipKey,
                        isShared: (owners[ownershipKey]?.count ?? 0) > 1, runtime: &runtime)
            state.tasks[id] = runtime
        }
    }

    /// Move the entire legacy folder when the old key identifies one known task. If a key
    /// was sanitized or truncated, migrate only that task's recorded files.
    private func migrateLogs(for taskID: String, oldKey: String, ownershipKey: String,
                             isShared: Bool, runtime: inout TaskRuntimeState?) {
        guard !taskID.isEmpty else { return }
        let old = logsURL.appendingPathComponent(oldKey, isDirectory: true)
        let new = logDirectory(taskID)
        let files = FileManager.default
        let oldExists = files.fileExists(atPath: old.path)
        guard oldExists || files.fileExists(atPath: new.path) else { return }
        // Keep a marker next to the old folder so its ownership never changes when an alias is deleted.
        let shared = logsURL.appendingPathComponent(".legacy-shared-\(Self.digest(Data(ownershipKey.utf8)))")
        if isShared, oldExists {
            let fd = open(shared.path, O_WRONLY | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
            if fd >= 0 { close(fd) }
            return
        }
        guard !files.fileExists(atPath: shared.path) else { return }
        let canMoveFolder = !oldKey.contains("_") && oldKey.count < 64 && oldKey.utf8.count <= 64
        if oldExists && canMoveFolder { _ = renamex_np(old.path, new.path, UInt32(RENAME_EXCL)) }

        if var state = runtime {
            updateRecordedLogPaths(in: &state, from: old, to: new)
            runtime = state
        }
    }

    private func updateRecordedLogPaths(in runtime: inout TaskRuntimeState, from old: URL, to new: URL) {
        let files = FileManager.default
        let root = logsURL.resolvingSymlinksInPath().standardizedFileURL.path
        func moveLog(_ path: String?) -> String? {
            guard let path else { return nil }
            let source = URL(fileURLWithPath: path)
            let parent = source.deletingLastPathComponent()
            guard parent.lastPathComponent == old.lastPathComponent,
                  parent.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path == root else { return path }
            let target = new.appendingPathComponent(source.lastPathComponent)
            if files.fileExists(atPath: source.path) {
                guard (try? prepareDirectory(new)) != nil else { return path }
                _ = renamex_np(source.path, target.path, UInt32(RENAME_EXCL))
            }
            return files.fileExists(atPath: target.path) && !files.fileExists(atPath: source.path) ? target.path : path
        }

        if let current = runtime.current { runtime.current?.logPath = moveLog(current.logPath) }
        for index in runtime.history.indices { runtime.history[index].logPath = moveLog(runtime.history[index].logPath) }
    }

    private func backupURL(for data: Data, of url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent("\(url.lastPathComponent).damaged-\(Self.digest(data))")
    }

    private func verifiedBackup(_ copy: URL, matches data: Data) -> Bool {
        (try? read(copy, followSymlinks: false)) == data
    }

    private func backup(_ data: Data, of url: URL) -> String? {
        let copy = backupURL(for: data, of: url)
        if FileManager.default.fileExists(atPath: copy.path) {
            return verifiedBackup(copy, matches: data) ? copy.path : nil
        }
        do {
            try write(data, to: copy, replaceExisting: false)
            return verifiedBackup(copy, matches: data) ? copy.path : nil
        } catch let error as POSIXError where error.code == .EEXIST {
            return verifiedBackup(copy, matches: data) ? copy.path : nil
        } catch {
            return nil
        }
    }

    private static func legacyLogKey(_ value: String) -> String {
        let allowed = value.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == "-" ? Character($0) : "_" }
        return String(allowed.prefix(64))
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func legacyOwnershipKey(_ key: String) -> String {
        key.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
            .precomposedStringWithCanonicalMapping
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
        case unsupportedVersion(Int), duplicateIDs, emptyID, invalidSchedule, embeddedNUL, notRegularFile, damaged(String), unreadableState(String)
        case unsafeReset, configLockTimedOut
        var errorDescription: String? {
            switch self {
            case .unsupportedVersion(let version): "unsupported version \(version)"
            case .duplicateIDs: "two tasks share an id"
            case .emptyID: "a task has an empty id"
            case .invalidSchedule: "a task has an invalid schedule"
            case .embeddedNUL: "a task contains a NUL character"
            case .notRegularFile: "expected a regular file"
            case .damaged(let message): message + " Fix or reset it in the app first."
            case .unreadableState(let reason): "Could not read state.json: \(reason). The file was left in place."
            case .configLockTimedOut: "The task list is busy in another process. Try again."
            case .unsafeReset: "Reset requires the same damaged tasks.json and a verified backup. Review the current task list and try again."
            }
        }
    }

    private static let stampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss.SSS'Z'"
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

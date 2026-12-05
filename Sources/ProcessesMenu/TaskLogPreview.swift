import Foundation

final class TaskWorkCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
}

/// One potentially blocking read at a time. A newer selection replaces the waiting
/// request and discards the active result without waiting for its syscall to return.
@MainActor
final class TaskLogPreviewReader {
    private struct Request {
        let id: UUID
        let path: String
        let lines: Int?
        let cancellation: TaskWorkCancellation
        var reply: CheckedContinuation<TaskStore.LogPreview?, Never>?

        mutating func cancel() {
            cancellation.cancel()
            reply?.resume(returning: nil)
            reply = nil
        }
    }

    private let queue = DispatchQueue(label: "local.processes.tasks.preview", qos: .utility)
    private let store: TaskStore
    private let read: @Sendable (TaskStore, String, Int?) -> TaskStore.LogPreview
    private var active: Request?
    private var latest: Request?

    init(store: TaskStore, read: @escaping @Sendable (TaskStore, String, Int?) -> TaskStore.LogPreview) {
        self.store = store
        self.read = read
    }

    func preview(at path: String, lines: Int?) async -> TaskStore.LogPreview? {
        let id = UUID()
        let cancellation = TaskWorkCancellation()
        let result: TaskStore.LogPreview? = await withTaskCancellationHandler {
            await withCheckedContinuation { reply in
                guard !cancellation.isCancelled else { reply.resume(returning: nil); return }
                let request = Request(id: id, path: path, lines: lines, cancellation: cancellation, reply: reply)
                if active == nil {
                    start(request)
                } else {
                    active?.cancel()
                    latest?.cancel()
                    latest = request
                }
            }
        } onCancel: {
            cancellation.cancel()
            Task { @MainActor [weak self] in self?.cancel(id) }
        }
        return cancellation.isCancelled ? nil : result
    }

    private func start(_ request: Request) {
        active = request
        let (id, path, lines, cancellation) = (request.id, request.path, request.lines, request.cancellation)
        queue.async { [weak self, store, read] in
            let result = cancellation.isCancelled ? nil : read(store, path, lines)
            Task { @MainActor [weak self] in self?.finish(id, result: result) }
        }
    }

    private func cancel(_ id: UUID) {
        if active?.id == id { active?.cancel() }
        if latest?.id == id {
            latest?.cancel()
            latest = nil
        }
    }

    private func finish(_ id: UUID, result: TaskStore.LogPreview?) {
        guard let request = active, request.id == id else { return }
        request.reply?.resume(returning: request.cancellation.isCancelled ? nil : result)
        active = nil
        if let waiting = latest {
            latest = nil
            start(waiting)
        }
    }
}

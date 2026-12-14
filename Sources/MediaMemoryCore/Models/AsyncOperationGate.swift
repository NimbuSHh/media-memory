import Foundation

enum AsyncOperationPriority: Int, Sendable {
    case background = 0
    case foreground = 1
}

/// A bounded asynchronous gate whose queued callers remain cancellable.
///
/// `CheckedContinuation<Void, Never>` queues cannot remove a cancelled waiter,
/// which makes unrelated UI actions wait behind work the user already stopped.
/// This gate gives every waiter an identity and resumes cancelled waiters with
/// `CancellationError` immediately.
actor AsyncOperationGate {
    private struct Waiter {
        let id: UUID
        let priority: AsyncOperationPriority
        let continuation: CheckedContinuation<Bool, Never>
    }

    private var capacity: Int
    private var occupied = 0
    private var waiters: [Waiter] = []

    init(capacity: Int = 1) {
        precondition(capacity > 0)
        self.capacity = capacity
    }

    /// Maintenance must never queue behind (and subsequently evict) new work.
    func acquireIfIdle() -> Bool {
        guard occupied == 0, waiters.isEmpty, !Task.isCancelled else { return false }
        occupied += 1
        return true
    }

    func acquire(priority: AsyncOperationPriority = .background) async throws {
        try Task.checkCancellation()
        let waiterID = UUID()
        let acquired = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if occupied < capacity {
                    occupied += 1
                    continuation.resume(returning: true)
                } else {
                    waiters.append(
                        Waiter(
                            id: waiterID,
                            priority: priority,
                            continuation: continuation
                        )
                    )
                }
            }
        } onCancel: {
            Task { await self.cancel(waiterID: waiterID) }
        }

        guard acquired, !Task.isCancelled else {
            if acquired {
                release()
            }
            throw CancellationError()
        }
    }

    func release() {
        precondition(occupied > 0)
        occupied -= 1
        admitWaiters()
    }

    func withPermit<T: Sendable>(
        priority: AsyncOperationPriority = .background,
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        try await acquire(priority: priority)
        defer { release() }
        return try await operation()
    }

    /// Shrinking never cancels work that already owns a slot.
    func setCapacity(_ value: Int) {
        precondition(value > 0)
        capacity = value
        admitWaiters()
    }

    private func admitWaiters() {
        while occupied < capacity,
              let priority = waiters.map(\.priority).max(by: { $0.rawValue < $1.rawValue }),
              let index = waiters.firstIndex(where: { $0.priority == priority }) {
            let waiter = waiters.remove(at: index)
            occupied += 1
            waiter.continuation.resume(returning: true)
        }
    }

    private func cancel(waiterID: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == waiterID }) else {
            return
        }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(returning: false)
    }
}

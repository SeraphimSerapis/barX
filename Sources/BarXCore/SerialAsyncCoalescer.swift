import Foundation

/// Serializes `@MainActor` async reconciliation passes without busy-waiting and coalesces
/// overlapping callers arriving while a pass is in flight into a single follow-up pass.
@MainActor
public final class SerialAsyncCoalescer<Result: Sendable> {
    private var isRunning = false
    private var pendingOperation: (@MainActor () async -> Result)?
    private var pendingWaiters: [CheckedContinuation<Result, Never>] = []
    private var activeTask: Task<Void, Never>?

    public init() {}

    /// Schedules `operation` to run on `@MainActor` after any currently active pass completes.
    ///
    /// Every caller is guaranteed that a full `operation` pass begins after `run` is entered
    /// (so synchronous `@MainActor` state changes made beforehand are always observed) and
    /// returns that pass's result. When multiple callers coalesce into the same queued pass,
    /// the latest supplied `operation` runs once for that batch.
    public func run(_ operation: @escaping @MainActor () async -> Result) async -> Result {
        await withCheckedContinuation { continuation in
            pendingOperation = operation
            pendingWaiters.append(continuation)
            if !isRunning {
                startLoop()
            }
        }
    }

    private func startLoop() {
        isRunning = true
        // Capture self strongly for the duration of the active loop so dropping external references
        // mid-flight cannot abandon unresumed continuations. Cleared when the loop returns to idle.
        activeTask = Task { @MainActor in
            while let operation = self.pendingOperation {
                let waiters = self.pendingWaiters
                self.pendingOperation = nil
                self.pendingWaiters.removeAll(keepingCapacity: true)

                let result = await operation()

                for waiter in waiters {
                    waiter.resume(returning: result)
                }
            }
            self.isRunning = false
            self.activeTask = nil
        }
    }
}

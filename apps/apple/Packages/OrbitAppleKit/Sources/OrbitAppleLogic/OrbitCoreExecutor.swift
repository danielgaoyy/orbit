import Foundation
import os

// MARK: - Fixed-Concurrency Core Executor (`apple-native-client-rfc.md` §3.3)

/// Priority lane segregating blocking UniFFI calls so background prewarms or heavy diffs
/// can never starve interactive delta pulls or user prompt submissions.
public enum OrbitCoreLane: String, Equatable, Hashable, Sendable {
    /// Latency-critical stage delta pulls, typing/terminal input, and live steering (`maxConcurrent = 2`).
    case userInteractive
    /// Explicit user RPCs (send prompt, git review, settings mutations, search; `maxConcurrent = 4`).
    case userInitiated
    /// Fast local SQLite persistence & reads (composer drafts, local prefs; `maxConcurrent = 2`),
    /// isolated from slow network/CLI `.utility` probes.
    case localStore
    /// Background prewarms, catalog refresh, telemetry, and quota polling (`maxConcurrent = 2`).
    case utility
}

/// Custom `Operation` for throwing work with strictly linearized, exactly-once continuation resumption.
///
/// Unlike `BlockOperation.addExecutionBlock`, cancelling this operation *before* `OperationQueue`
/// schedules `main()` immediately resumes the awaiting continuation with `CancellationError()`
/// so queued callers (and `cancelQueued(on:)`) NEVER hang or leak continuations.
private final class OrbitCancellableOperation<T: Sendable>: Operation, @unchecked Sendable {
    private struct State {
        var continuation: CheckedContinuation<T, Error>?
        var started = false
        var cancelledBeforeStart = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let work: @Sendable () throws -> T

    init(work: @escaping @Sendable () throws -> T) {
        self.work = work
        super.init()
    }

    func attachContinuation(_ continuation: CheckedContinuation<T, Error>) {
        let shouldResumeCancelled: CheckedContinuation<T, Error>? = state.withLock { st in
            if st.cancelledBeforeStart || self.isCancelled {
                st.cancelledBeforeStart = true
                return continuation
            }
            st.continuation = continuation
            return nil
        }
        shouldResumeCancelled?.resume(throwing: CancellationError())
    }

    override func cancel() {
        let pendingToFail: CheckedContinuation<T, Error>? = state.withLock { st in
            guard !st.started else { return nil }
            st.cancelledBeforeStart = true
            let cont = st.continuation
            st.continuation = nil
            return cont
        }
        super.cancel()
        pendingToFail?.resume(throwing: CancellationError())
    }

    override func main() {
        let shouldRun: Bool = state.withLock { st in
            guard !st.cancelledBeforeStart, !self.isCancelled, st.continuation != nil else {
                return false
            }
            st.started = true
            return true
        }
        guard shouldRun else { return }

        let outcome: Result<T, Error>
        do {
            outcome = .success(try work())
        } catch {
            outcome = .failure(error)
        }

        let cont: CheckedContinuation<T, Error>? = state.withLock { st in
            let existing = st.continuation
            st.continuation = nil
            return existing
        }
        guard let cont else { return }
        switch outcome {
        case let .success(value):
            cont.resume(returning: value)
        case let .failure(error):
            cont.resume(throwing: error)
        }
    }
}

/// Non-cancellable `Operation` for non-throwing work (`run(lane:_:)`) that cannot surface
/// `CancellationError`; guaranteed to execute and resume its continuation exactly once even
/// when `cancelQueued(on:)` drops cancellable throwing operations on the same lane.
private final class OrbitNonCancellableOperation<T: Sendable>: Operation, @unchecked Sendable {
    private let work: @Sendable () -> T
    private let state = OSAllocatedUnfairLock<CheckedContinuation<T, Never>?>(initialState: nil)

    init(work: @escaping @Sendable () -> T) {
        self.work = work
        super.init()
    }

    func attachContinuation(_ continuation: CheckedContinuation<T, Never>) {
        state.withLock { $0 = continuation }
    }

    override func cancel() {
        // Intentionally ignore cancel() so non-throwing `run` callers never leak continuations.
    }

    override func main() {
        let value = work()
        let cont: CheckedContinuation<T, Never>? = state.withLock { existing in
            let current = existing
            existing = nil
            return current
        }
        cont?.resume(returning: value)
    }
}

/// Fixed-width `OperationQueue` executor replacing unbounded `Task.detached` / GCD concurrent fan-out
/// for synchronous UniFFI `OrbitMobileCore` / `OrbitDesktopCore` calls.
///
/// Guarantees:
/// - Never executes Rust FFI on `@MainActor`.
/// - Strictly caps concurrency per lane to prevent thread explosion against Swift's cooperative pool.
/// - `runThrowing` & `cancelQueued(on:)` resume queued waiters immediately with `CancellationError`
///   without ever leaking or hanging a checked continuation.
public final class OrbitCoreExecutor: @unchecked Sendable {
    public static let shared = OrbitCoreExecutor()

    private let interactiveQueue: OperationQueue
    private let initiatedQueue: OperationQueue
    private let localStoreQueue: OperationQueue
    private let utilityQueue: OperationQueue

    public init(
        interactiveWidth: Int = 2,
        initiatedWidth: Int = 4,
        utilityWidth: Int = 2,
        localStoreWidth: Int = 2
    ) {
        self.interactiveQueue = Self.makeQueue(
            name: "dev.orbit.core.interactive",
            qos: .userInteractive,
            maxConcurrent: max(1, interactiveWidth)
        )
        self.initiatedQueue = Self.makeQueue(
            name: "dev.orbit.core.initiated",
            qos: .userInitiated,
            maxConcurrent: max(1, initiatedWidth)
        )
        self.localStoreQueue = Self.makeQueue(
            name: "dev.orbit.core.localStore",
            qos: .userInitiated,
            maxConcurrent: max(1, localStoreWidth)
        )
        self.utilityQueue = Self.makeQueue(
            name: "dev.orbit.core.utility",
            qos: .utility,
            maxConcurrent: max(1, utilityWidth)
        )
    }

    /// Runs non-throwing work on `lane`. Guaranteed to resume once; not aborted by `cancelQueued(on:)`.
    public func run<T: Sendable>(
        lane: OrbitCoreLane = .userInitiated,
        _ work: @escaping @Sendable () -> T
    ) async -> T {
        let queue = queue(for: lane)
        let op = OrbitNonCancellableOperation(work: work)
        return await withCheckedContinuation { continuation in
            op.attachContinuation(continuation)
            queue.addOperation(op)
        }
    }

    /// Runs cancellable non-throwing work on `lane`. If the calling Swift `Task` is cancelled
    /// before execution begins, returns `nil` immediately without consuming a lane slot or running `work`.
    public func runCancellable<T: Sendable>(
        lane: OrbitCoreLane = .userInitiated,
        _ work: @escaping @Sendable () -> T
    ) async -> T? {
        do {
            return try await runThrowing(lane: lane) {
                work()
            }
        } catch is CancellationError {
            return nil
        } catch {
            return nil
        }
    }

    /// Runs cancellable throwing work on `lane`. If the Swift `Task` is cancelled or
    /// `cancelQueued(on:)` is invoked before the operation starts, resumes immediately with
    /// `CancellationError()` without executing `work`.
    public func runThrowing<T: Sendable>(
        lane: OrbitCoreLane = .userInitiated,
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        if Task.isCancelled {
            throw CancellationError()
        }
        let queue = queue(for: lane)
        let op = OrbitCancellableOperation(work: work)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                op.attachContinuation(continuation)
                queue.addOperation(op)
            }
        } onCancel: {
            op.cancel()
        }
    }

    /// Cancels all queued (not-yet-started) cancellable operations on `lane`, waking every
    /// pending `runThrowing` caller immediately with `CancellationError`. Non-throwing `run`
    /// operations on the same lane are preserved and still complete cleanly.
    public func cancelQueued(on lane: OrbitCoreLane) {
        queue(for: lane).cancelAllOperations()
    }

    private func queue(for lane: OrbitCoreLane) -> OperationQueue {
        switch lane {
        case .userInteractive: return interactiveQueue
        case .userInitiated: return initiatedQueue
        case .localStore: return localStoreQueue
        case .utility: return utilityQueue
        }
    }

    private static func makeQueue(
        name: String,
        qos: QualityOfService,
        maxConcurrent: Int
    ) -> OperationQueue {
        let q = OperationQueue()
        q.name = name
        q.qualityOfService = qos
        q.maxConcurrentOperationCount = maxConcurrent
        return q
    }
}

import Foundation
#if canImport(os)
import os
#endif
#if canImport(ObjectiveC)
import ObjectiveC
#endif

// MARK: - Fixed-Concurrency 2 MiB-Stack Core Executor (`apple-native-client-rfc.md` §3.3)

/// Portable unfair/mutex lock wrapper using `OSAllocatedUnfairLock` on Apple platforms and
/// `NSLock` on Linux SwiftPM so `OrbitAppleLogicTests` run cleanly on both macOS and Linux.
private final class OrbitFastLock<State>: @unchecked Sendable {
    #if canImport(os)
    private let inner: OSAllocatedUnfairLock<State>
    init(initialState: State) {
        self.inner = OSAllocatedUnfairLock(initialState: initialState)
    }
    func withLock<R>(_ body: (inout State) throws -> R) rethrows -> R {
        try inner.withLockUnchecked(body)
    }
    #else
    private let lock = NSLock()
    private var state: State
    init(initialState: State) {
        self.state = initialState
    }
    func withLock<R>(_ body: (inout State) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(&state)
    }
    #endif
}

/// Priority lane segregating blocking UniFFI calls so background prewarms, high-RTT terminal
/// writes, or heavy diffs can never starve interactive delta pulls or user prompt submissions.
public enum OrbitCoreLane: String, Equatable, Hashable, Sendable {
    /// Latency-critical stage delta pulls and live steering (`maxConcurrent = 2`).
    case userInteractive
    /// Dedicated strict-FIFO lane for raw PTY terminal input writes (`maxConcurrent = 1`) so
    /// high-RTT Relay terminal keystrokes preserve exact byte order and never block 30Hz Stage deltas.
    case terminalInput
    /// Explicit user RPCs (send prompt, git review, settings mutations, search; `maxConcurrent = 4`).
    case userInitiated
    /// Fast local SQLite persistence & reads (composer drafts, local prefs; `maxConcurrent = 2`),
    /// isolated from slow network/CLI `.utility` probes.
    case localStore
    /// Background prewarms, catalog refresh, telemetry, and quota polling (`maxConcurrent = 2`).
    case utility
}

private protocol OrbitLaneJob: AnyObject, Sendable {
    func cancelBeforeStart()
    func execute()
}

/// Cancellable throwing lane job with strictly linearized, exactly-once continuation resumption.
/// Cancelling before worker pickup immediately resumes the awaiting caller with `CancellationError()`.
private final class OrbitCancellableLaneJob<T: Sendable>: OrbitLaneJob, @unchecked Sendable {
    private struct State {
        var continuation: CheckedContinuation<T, Error>?
        var started = false
        var cancelledBeforeStart = false
    }

    private let state = OrbitFastLock(initialState: State())
    private let work: @Sendable () throws -> T

    init(work: @escaping @Sendable () throws -> T) {
        self.work = work
    }

    func attachContinuation(_ continuation: CheckedContinuation<T, Error>) {
        let shouldResumeCancelled: CheckedContinuation<T, Error>? = state.withLock { st in
            if st.cancelledBeforeStart {
                return continuation
            }
            st.continuation = continuation
            return nil
        }
        shouldResumeCancelled?.resume(throwing: CancellationError())
    }

    func cancelBeforeStart() {
        let pendingToFail: CheckedContinuation<T, Error>? = state.withLock { st in
            guard !st.started else { return nil }
            st.cancelledBeforeStart = true
            let cont = st.continuation
            st.continuation = nil
            return cont
        }
        pendingToFail?.resume(throwing: CancellationError())
    }

    func execute() {
        let shouldRun: Bool = state.withLock { st in
            guard !st.cancelledBeforeStart, st.continuation != nil else {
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

/// Non-cancellable lane job for `run(lane:_:)` guaranteed to execute and resume once even when
/// `cancelQueued(on:)` drops cancellable jobs on the same lane.
private final class OrbitNonCancellableLaneJob<T: Sendable>: OrbitLaneJob, @unchecked Sendable {
    private let work: @Sendable () -> T
    private let state = OrbitFastLock<CheckedContinuation<T, Never>?>(initialState: nil)

    init(work: @escaping @Sendable () -> T) {
        self.work = work
    }

    func attachContinuation(_ continuation: CheckedContinuation<T, Never>) {
        state.withLock { $0 = continuation }
    }

    func cancelBeforeStart() {
        // Intentionally ignore cancelBeforeStart() so non-throwing `run` callers never drop.
    }

    func execute() {
        let value = work()
        let cont: CheckedContinuation<T, Never>? = state.withLock { existing in
            let current = existing
            existing = nil
            return current
        }
        cont?.resume(returning: value)
    }
}

/// Synchronous fire-and-forget FIFO lane job for `enqueue(lane:_:)` so callers (such as PTY
/// keystroke streams) insert work directly into the lane's locked queue in exact call order
/// without an intermediate unstructured Swift `Task` hop that could reorder consecutive calls.
private final class OrbitFireAndForgetLaneJob: OrbitLaneJob, @unchecked Sendable {
    private let work: @Sendable () -> Void

    init(work: @escaping @Sendable () -> Void) {
        self.work = work
    }

    func cancelBeforeStart() {}

    func execute() {
        work()
    }
}

/// Lazy-spawned fixed-width pool of persistent `2 MiB`-stack `Foundation.Thread` workers.
///
/// Unlike `OperationQueue` (which borrows transient `512 KiB`-stack GCD threads and forced Rust's
/// `OrbitAppCore::run_mobile_rpc` to `pthread_create` + `vm_allocate(2 MiB)` a brand-new OS thread
/// on every single UniFFI call), each worker thread here allocates a `2 MiB` stack once and invokes
/// `OrbitCoreExecutor`'s thread-init hook (`orbitMarkCurrentThreadLargeStack()`), eliminating 100%
/// of per-RPC OS thread creation across macOS and iOS.
private final class OrbitFixedStackLanePool: @unchecked Sendable {
    private let name: String
    private let qos: QualityOfService
    private let maxWorkers: Int
    private let condition = NSCondition()
    private var queue: [any OrbitLaneJob] = []
    private var headIndex: Int = 0
    private var spawnedWorkers: Int = 0
    private var idleWorkers: Int = 0
    private var executingWorkers: Int = 0
    private var isShutdown: Bool = false

    init(name: String, qos: QualityOfService, maxWorkers: Int) {
        self.name = name
        self.qos = qos
        self.maxWorkers = max(1, maxWorkers)
    }

    deinit {
        condition.lock()
        isShutdown = true
        condition.broadcast()
        condition.unlock()
    }

    func enqueue(_ job: any OrbitLaneJob) {
        var workerNumberToSpawn: Int? = nil
        condition.lock()
        queue.append(job)
        let pendingJobs = queue.count - headIndex
        let availableWorkers = spawnedWorkers - executingWorkers
        if idleWorkers > 0 {
            condition.signal()
        }
        if pendingJobs > availableWorkers && spawnedWorkers < maxWorkers {
            spawnedWorkers += 1
            workerNumberToSpawn = spawnedWorkers
        }
        condition.unlock()

        if let workerIdx = workerNumberToSpawn {
            let workerName = "\(name).\(workerIdx)"
            let thread = Thread { [weak self] in
                #if os(Linux)
                // Linux `pthread_setname_np` rejects names > 15 bytes (`TASK_COMM_LEN - 1`) with `ERANGE`.
                let shortName = workerName.replacingOccurrences(of: "dev.orbit.core.", with: "")
                Thread.current.name = String(shortName.prefix(15))
                #else
                Thread.current.name = workerName
                #endif
                self?.workerLoop()
            }
            #if !os(Linux)
            thread.name = workerName
            #endif
            thread.stackSize = OrbitCoreExecutor.workerStackSizeBytes
            thread.qualityOfService = qos
            thread.start()
        }
    }

    func cancelQueued() {
        condition.lock()
        let pendingSlice = headIndex < queue.count ? Array(queue[headIndex..<queue.count]) : []
        condition.unlock()
        for job in pendingSlice {
            job.cancelBeforeStart()
        }
    }

    private func workerLoop() {
        var appliedHookCount = 0
        condition.lock()
        while true {
            while headIndex >= queue.count && !isShutdown {
                idleWorkers += 1
                condition.wait()
                idleWorkers -= 1
            }
            if isShutdown && headIndex >= queue.count {
                condition.unlock()
                return
            }
            let job = queue[headIndex]
            headIndex += 1
            if headIndex >= 64 && headIndex * 2 >= queue.count {
                queue.removeFirst(headIndex)
                headIndex = 0
            } else if headIndex == queue.count {
                queue.removeAll(keepingCapacity: true)
                headIndex = 0
            }
            executingWorkers += 1
            condition.unlock()

            let pendingHooks = OrbitCoreExecutor.pendingThreadInitHooks(since: appliedHookCount)
            if !pendingHooks.isEmpty {
                appliedHookCount += pendingHooks.count
                for hook in pendingHooks {
                    hook()
                }
            }

            #if canImport(ObjectiveC)
            autoreleasepool {
                job.execute()
            }
            #else
            job.execute()
            #endif

            condition.lock()
            executingWorkers -= 1
        }
    }
}

/// Fixed-width persistent `2 MiB`-stack executor for synchronous UniFFI `OrbitMobileCore` /
/// `OrbitDesktopCore` calls.
///
/// Guarantees:
/// - Never executes Rust FFI on `@MainActor`.
/// - Zero per-RPC `2 MiB` OS thread creation once `registerThreadInitHook` wires
///   `orbitMarkCurrentThreadLargeStack()`.
/// - Strictly caps concurrency per lane (with an isolated strict-FIFO `.terminalInput` lane) to
///   prevent thread explosion or high-RTT Relay head-of-line blocking.
/// - `runThrowing` & `cancelQueued(on:)` resume queued waiters immediately with `CancellationError`
///   without ever leaking or hanging a checked continuation.
public final class OrbitCoreExecutor: @unchecked Sendable {
    public static let shared = OrbitCoreExecutor()
    public static let workerStackSizeBytes: Int = 2 * 1024 * 1024

    private struct ThreadInitHookState {
        var hooks: [@Sendable () -> Void] = []
    }

    private static let threadInitHookLock = OrbitFastLock(initialState: ThreadInitHookState())

    /// Registers a per-worker-thread startup hook (e.g. `orbitMarkCurrentThreadLargeStack()`).
    /// Safe to call before or after worker threads have spawned; each worker executes every
    /// registered hook once in registration order without dropping subsequent hooks.
    public static func registerThreadInitHook(_ hook: @escaping @Sendable () -> Void) {
        threadInitHookLock.withLock { st in
            st.hooks.append(hook)
        }
    }

    fileprivate static func pendingThreadInitHooks(since appliedCount: Int) -> [@Sendable () -> Void] {
        threadInitHookLock.withLock { st in
            guard appliedCount < st.hooks.count else { return [] }
            return Array(st.hooks[appliedCount..<st.hooks.count])
        }
    }

    private let interactivePool: OrbitFixedStackLanePool
    private let terminalInputPool: OrbitFixedStackLanePool
    private let initiatedPool: OrbitFixedStackLanePool
    private let localStorePool: OrbitFixedStackLanePool
    private let utilityPool: OrbitFixedStackLanePool

    public init(
        interactiveWidth: Int = 2,
        terminalInputWidth: Int = 1,
        initiatedWidth: Int = 4,
        utilityWidth: Int = 2,
        localStoreWidth: Int = 2
    ) {
        self.interactivePool = OrbitFixedStackLanePool(
            name: "dev.orbit.core.interactive",
            qos: .userInteractive,
            maxWorkers: interactiveWidth
        )
        self.terminalInputPool = OrbitFixedStackLanePool(
            name: "dev.orbit.core.terminalInput",
            qos: .userInteractive,
            maxWorkers: terminalInputWidth
        )
        self.initiatedPool = OrbitFixedStackLanePool(
            name: "dev.orbit.core.initiated",
            qos: .userInitiated,
            maxWorkers: initiatedWidth
        )
        self.localStorePool = OrbitFixedStackLanePool(
            name: "dev.orbit.core.localStore",
            qos: .userInitiated,
            maxWorkers: localStoreWidth
        )
        self.utilityPool = OrbitFixedStackLanePool(
            name: "dev.orbit.core.utility",
            qos: .utility,
            maxWorkers: utilityWidth
        )
    }

    /// Synchronously enqueues fire-and-forget work onto `lane` in strict caller order without
    /// spawning an intermediate Swift `Task` (guaranteeing deterministic FIFO ordering for
    /// back-to-back `.terminalInput` keystrokes).
    public func enqueue(
        lane: OrbitCoreLane = .terminalInput,
        _ work: @escaping @Sendable () -> Void
    ) {
        pool(for: lane).enqueue(OrbitFireAndForgetLaneJob(work: work))
    }

    /// Runs non-throwing work on `lane`. Guaranteed to resume once; not aborted by `cancelQueued(on:)`.
    public func run<T: Sendable>(
        lane: OrbitCoreLane = .userInitiated,
        _ work: @escaping @Sendable () -> T
    ) async -> T {
        let pool = pool(for: lane)
        let job = OrbitNonCancellableLaneJob(work: work)
        return await withCheckedContinuation { continuation in
            job.attachContinuation(continuation)
            pool.enqueue(job)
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
    /// `cancelQueued(on:)` is invoked before the job starts, resumes immediately with
    /// `CancellationError()` without executing `work`.
    public func runThrowing<T: Sendable>(
        lane: OrbitCoreLane = .userInitiated,
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        if Task.isCancelled {
            throw CancellationError()
        }
        let pool = pool(for: lane)
        let job = OrbitCancellableLaneJob(work: work)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                job.attachContinuation(continuation)
                pool.enqueue(job)
            }
        } onCancel: {
            job.cancelBeforeStart()
        }
    }

    /// Cancels all queued (not-yet-started) cancellable jobs on `lane`, waking every pending
    /// `runThrowing` caller immediately with `CancellationError`. Non-throwing `run` jobs on the
    /// same lane are preserved and still complete cleanly.
    public func cancelQueued(on lane: OrbitCoreLane) {
        pool(for: lane).cancelQueued()
    }

    private func pool(for lane: OrbitCoreLane) -> OrbitFixedStackLanePool {
        switch lane {
        case .userInteractive: return interactivePool
        case .terminalInput: return terminalInputPool
        case .userInitiated: return initiatedPool
        case .localStore: return localStorePool
        case .utility: return utilityPool
        }
    }
}

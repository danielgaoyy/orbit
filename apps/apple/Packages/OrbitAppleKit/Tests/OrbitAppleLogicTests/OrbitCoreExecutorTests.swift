import Foundation
import OrbitAppleLogic
#if canImport(os)
import os
#else
internal final class OSAllocatedUnfairLock<State>: @unchecked Sendable {
    private let lock = NSLock()
    private var state: State
    init(initialState: State) { self.state = initialState }
    func withLock<R>(_ body: (inout State) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(&state)
    }
}
#endif
import XCTest

final class OrbitCoreExecutorTests: XCTestCase {
    func testCancellingQueuedThrowingTaskResumesImmediatelyWithoutHanging() async throws {
        let executor = OrbitCoreExecutor(interactiveWidth: 1, initiatedWidth: 1, utilityWidth: 1)
        let blockerStarted = DispatchSemaphore(value: 0)
        let releaseBlocker = DispatchSemaphore(value: 0)

        let blocker = Task {
            await executor.run(lane: .userInteractive) {
                blockerStarted.signal()
                releaseBlocker.wait()
                return "done"
            }
        }
        XCTAssertEqual(blockerStarted.wait(timeout: .now() + 2), .success)

        let workExecuted = OSAllocatedUnfairLock(initialState: false)
        let queued = Task<Int, Error> {
            try await executor.runThrowing(lane: .userInteractive) {
                workExecuted.withLock { $0 = true }
                return 42
            }
        }

        // Let `queued` enqueue behind the width-1 blocker, then cancel BEFORE it starts.
        try await Task.sleep(nanoseconds: 40_000_000)
        queued.cancel()

        do {
            _ = try await queued.value
            XCTFail("Expected CancellationError for cancelled queued operation")
        } catch is CancellationError {
            // Expected! Resumed immediately even while blocker still holds the sole slot.
        }

        XCTAssertFalse(workExecuted.withLock { $0 }, "Cancelled queued work must not execute")
        releaseBlocker.signal()
        let blockerResult = await blocker.value
        XCTAssertEqual(blockerResult, "done")
    }

    func testCancelQueuedWakesAllPendingThrowingWaitersWhilePreservingNonThrowingRun() async throws {
        let executor = OrbitCoreExecutor(interactiveWidth: 1, initiatedWidth: 1, utilityWidth: 1)
        let blockerStarted = DispatchSemaphore(value: 0)
        let releaseBlocker = DispatchSemaphore(value: 0)

        let blocker = Task {
            await executor.run(lane: .userInitiated) {
                blockerStarted.signal()
                releaseBlocker.wait()
                return 1
            }
        }
        XCTAssertEqual(blockerStarted.wait(timeout: .now() + 2), .success)

        // Queue 5 throwing operations + 1 non-throwing operation behind the blocker.
        let throwingTasks = (0..<5).map { idx in
            Task<Int, Error> {
                try await executor.runThrowing(lane: .userInitiated) {
                    idx
                }
            }
        }
        let nonThrowingQueued = Task<Int, Never> {
            await executor.run(lane: .userInitiated) {
                99
            }
        }

        try await Task.sleep(nanoseconds: 50_000_000)
        executor.cancelQueued(on: .userInitiated)

        for task in throwingTasks {
            do {
                _ = try await task.value
                XCTFail("Expected CancellationError from cancelQueued(on:)")
            } catch is CancellationError {
                // Expected!
            }
        }

        // Release blocker and confirm both blocker and queued non-throwing `run` complete cleanly.
        releaseBlocker.signal()
        let first = await blocker.value
        let second = await nonThrowingQueued.value
        XCTAssertEqual(first, 1)
        XCTAssertEqual(second, 99)
    }

    func testThrowingErrorAndSuccessRoundTrip() async throws {
        struct SampleError: Error, Equatable {}
        let executor = OrbitCoreExecutor()

        let ok = try await executor.runThrowing(lane: .utility) { "orbit" }
        XCTAssertEqual(ok, "orbit")

        do {
            let _: Int = try await executor.runThrowing(lane: .utility) {
                throw SampleError()
            }
            XCTFail("Expected SampleError")
        } catch is SampleError {
            // Expected!
        }
    }

    func testRunCancellableReturnsNilWithoutExecutingWhenCancelledBeforeStart() async throws {
        let executor = OrbitCoreExecutor(interactiveWidth: 1, initiatedWidth: 1, utilityWidth: 1)
        let blockerStarted = DispatchSemaphore(value: 0)
        let releaseBlocker = DispatchSemaphore(value: 0)

        let blocker = Task {
            await executor.run(lane: .userInitiated) {
                blockerStarted.signal()
                releaseBlocker.wait()
                return "blocking"
            }
        }
        XCTAssertEqual(blockerStarted.wait(timeout: .now() + 2), .success)

        let ranWork = OSAllocatedUnfairLock(initialState: false)
        let queued = Task<String?, Never> {
            await executor.runCancellable(lane: .userInitiated) {
                ranWork.withLock { $0 = true }
                return "should-not-run"
            }
        }
        try await Task.sleep(nanoseconds: 35_000_000)
        queued.cancel()

        let result = await queued.value
        XCTAssertNil(result)
        XCTAssertFalse(ranWork.withLock { $0 }, "Cancelled runCancellable must not execute queued work")

        releaseBlocker.signal()
        _ = await blocker.value
    }

    func testLocalStoreLaneRemainsResponsiveWhileUtilityLaneIsSaturated() async {
        let executor = OrbitCoreExecutor(
            interactiveWidth: 1,
            initiatedWidth: 1,
            utilityWidth: 1,
            localStoreWidth: 2
        )
        let utilityStarted = DispatchSemaphore(value: 0)
        let releaseUtility = DispatchSemaphore(value: 0)

        let slowUtilityProbe = Task {
            await executor.run(lane: .utility) {
                utilityStarted.signal()
                releaseUtility.wait()
                return "utility-done"
            }
        }
        XCTAssertEqual(utilityStarted.wait(timeout: .now() + 2), .success)

        // While `.utility` is 100% blocked, `.localStore` draft reads/writes complete immediately!
        let localRead = await executor.run(lane: .localStore) {
            "draft-sqlite-hit"
        }
        XCTAssertEqual(localRead, "draft-sqlite-hit")

        releaseUtility.signal()
        let utilityResult = await slowUtilityProbe.value
        XCTAssertEqual(utilityResult, "utility-done")
    }

    func testTerminalInputLanePreservesStrictFifoOrderAndRuns2MiBThreadWithInitHook() async {
        let hookThreadNames = OSAllocatedUnfairLock(initialState: Set<String>())
        OrbitCoreExecutor.registerThreadInitHook {
            hookThreadNames.withLock { _ = $0.insert(Thread.current.name ?? "") }
        }

        let executor = OrbitCoreExecutor(
            interactiveWidth: 2,
            initiatedWidth: 1,
            utilityWidth: 1,
            localStoreWidth: 1
        )
        let recorded = OSAllocatedUnfairLock(initialState: [Int]())
        let stackSizeSeen = OSAllocatedUnfairLock(initialState: 0)

        for idx in 0..<24 {
            executor.enqueue(lane: .terminalInput) {
                if idx == 0 {
                    stackSizeSeen.withLock { $0 = Thread.current.stackSize }
                }
                recorded.withLock { $0.append(idx) }
            }
        }
        // Drain the single-worker FIFO lane cleanly via a tail barrier job.
        await executor.run(lane: .terminalInput) {}

        XCTAssertEqual(recorded.withLock { $0 }, Array(0..<24))
        XCTAssertGreaterThanOrEqual(stackSizeSeen.withLock { $0 }, OrbitCoreExecutor.workerStackSizeBytes)
        XCTAssertTrue(
            hookThreadNames.withLock { names in
                #if os(Linux)
                names.contains(where: { $0.hasPrefix("terminalInput.") })
                #else
                names.contains(where: { $0.hasPrefix("dev.orbit.core.terminalInput.") })
                #endif
            },
            "Worker thread init hook must fire on dedicated 2 MiB worker startup"
        )
    }

    func testConcurrentBurstScalesUpToMaxWorkersWhenFirstWorkerIsIdle() async {
        let executor = OrbitCoreExecutor(
            interactiveWidth: 1,
            initiatedWidth: 4,
            utilityWidth: 1,
            localStoreWidth: 1
        )
        // Warm worker 1 and let it go idle.
        let warm = await executor.run(lane: .userInitiated) { "warmed" }
        XCTAssertEqual(warm, "warmed")
        try? await Task.sleep(nanoseconds: 25_000_000)

        // Dispatch a simultaneous burst of 4 jobs that each wait for all 4 workers to enter concurrently.
        let allFourEntered = DispatchSemaphore(value: 0)
        let releaseAll = DispatchSemaphore(value: 0)
        let enteredCount = OSAllocatedUnfairLock(initialState: 0)

        let burst = (0..<4).map { idx in
            Task {
                await executor.run(lane: .userInitiated) {
                    let nowCount = enteredCount.withLock { count -> Int in
                        count += 1
                        return count
                    }
                    if nowCount == 4 {
                        allFourEntered.signal()
                    }
                    _ = releaseAll.wait(timeout: .now() + 3)
                    return idx
                }
            }
        }

        XCTAssertEqual(
            allFourEntered.wait(timeout: .now() + 2),
            .success,
            "All 4 workers must spawn and execute concurrently during a burst from idle-1 state"
        )
        for _ in 0..<4 {
            releaseAll.signal()
        }
        for task in burst {
            _ = await task.value
        }
    }

    func testReducerCustomFastEqualityShortCircuitsUnchangedTurnRevision() {
        struct RevisionedTurn: Equatable {
            let key: String
            let turnRevision: UInt64
            var heavyPayloadChecks: Int
        }

        var deepEqualityCount = 0
        func fastEqual(_ lhs: RevisionedTurn, _ rhs: RevisionedTurn) -> Bool {
            if lhs.turnRevision != 0 && rhs.turnRevision != 0 {
                return lhs.key == rhs.key && lhs.turnRevision == rhs.turnRevision
            }
            deepEqualityCount += 1
            return lhs == rhs
        }

        var turns = [
            RevisionedTurn(key: "t1", turnRevision: 10, heavyPayloadChecks: 1),
            RevisionedTurn(key: "t2", turnRevision: 20, heavyPayloadChecks: 2),
        ]
        let sameRevResult = OrbitStageStoreReducer.applyTailSliceInPlace(
            turns: &turns,
            replaceFrom: 1,
            changedTurns: [RevisionedTurn(key: "t2", turnRevision: 20, heavyPayloadChecks: 999)],
            keyOf: \.key,
            areEqual: fastEqual
        )
        XCTAssertFalse(sameRevResult.turnsChanged)
        XCTAssertEqual(deepEqualityCount, 0)
        XCTAssertEqual(turns[1].heavyPayloadChecks, 2)

        let bumpedRevResult = OrbitStageStoreReducer.applyTailSliceInPlace(
            turns: &turns,
            replaceFrom: 1,
            changedTurns: [RevisionedTurn(key: "t2", turnRevision: 21, heavyPayloadChecks: 999)],
            keyOf: \.key,
            areEqual: fastEqual
        )
        XCTAssertTrue(bumpedRevResult.turnsChanged)
        XCTAssertEqual(turns[1].turnRevision, 21)
        XCTAssertEqual(turns[1].heavyPayloadChecks, 999)
    }
}

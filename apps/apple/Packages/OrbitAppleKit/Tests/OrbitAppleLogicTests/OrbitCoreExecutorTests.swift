import Foundation
import OrbitAppleLogic
import os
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
}

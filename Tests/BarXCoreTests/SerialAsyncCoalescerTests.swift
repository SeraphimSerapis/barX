import Testing
@testable import BarXCore

@MainActor
private final class CoalescerTestState {
    var inFlight = 0
    var maxConcurrent = 0
    var executions = 0
    var value = "v1"
    var enqueuedCallers = 0
    var passOneCancelled: Bool?
    var followUpRan = false
    var passOneDidStart = false
    var passOneStarted: CheckedContinuation<Void, Never>?
    var releasePassOne: CheckedContinuation<Void, Never>?

    func signalPassOneStarted() {
        passOneDidStart = true
        passOneStarted?.resume()
        passOneStarted = nil
    }

    func waitForPassOneStart() async {
        if !passOneDidStart {
            await withCheckedContinuation { continuation in
                passOneStarted = continuation
            }
        }
    }

    func waitForRelease() async {
        await withCheckedContinuation { continuation in
            releasePassOne = continuation
        }
    }

    func release() {
        releasePassOne?.resume()
        releasePassOne = nil
    }
}

@MainActor
struct SerialAsyncCoalescerTests {
    @Test func completesAllConcurrentZeroSuspensionPassesWithoutLivelock() async {
        let coalescer = SerialAsyncCoalescer<Int>()
        let harness = CoalescerTestState()

        let tasks = (1...20).map { i in
            Task { @MainActor in
                await coalescer.run {
                    harness.inFlight += 1
                    harness.maxConcurrent = max(harness.maxConcurrent, harness.inFlight)
                    harness.executions += 1
                    defer { harness.inFlight -= 1 }
                    return i
                }
            }
        }

        var results: [Int] = []
        for task in tasks {
            results.append(await task.value)
        }

        #expect(results.count == 20)
        #expect(harness.maxConcurrent == 1)
        #expect(harness.executions >= 1 && harness.executions <= 20)
    }

    @Test func serializesAndCoalescesOverlappingCallersAcrossSuspension() async {
        let coalescer = SerialAsyncCoalescer<String>()
        let harness = CoalescerTestState()

        let caller1 = Task { @MainActor in
            await coalescer.run {
                harness.inFlight += 1
                harness.maxConcurrent = max(harness.maxConcurrent, harness.inFlight)
                harness.executions += 1
                let captured = harness.value
                harness.signalPassOneStarted()
                await harness.waitForRelease()
                harness.inFlight -= 1
                return captured
            }
        }

        await harness.waitForPassOneStart()

        harness.value = "v2"
        let caller2 = Task { @MainActor in
            harness.enqueuedCallers += 1
            return await coalescer.run {
                harness.inFlight += 1
                harness.maxConcurrent = max(harness.maxConcurrent, harness.inFlight)
                harness.executions += 1
                let captured = harness.value
                harness.inFlight -= 1
                return captured
            }
        }

        harness.value = "v3"
        let caller3 = Task { @MainActor in
            harness.enqueuedCallers += 1
            return await coalescer.run {
                harness.inFlight += 1
                harness.maxConcurrent = max(harness.maxConcurrent, harness.inFlight)
                harness.executions += 1
                let captured = harness.value
                harness.inFlight -= 1
                return captured
            }
        }

        harness.value = "v4"
        let caller4 = Task { @MainActor in
            harness.enqueuedCallers += 1
            return await coalescer.run {
                harness.inFlight += 1
                harness.maxConcurrent = max(harness.maxConcurrent, harness.inFlight)
                harness.executions += 1
                let captured = harness.value
                harness.inFlight -= 1
                return captured
            }
        }

        while harness.enqueuedCallers < 3 {
            await Task.yield()
        }
        await Task.yield()
        harness.release()

        let r1 = await caller1.value
        let r2 = await caller2.value
        let r3 = await caller3.value
        let r4 = await caller4.value

        #expect(harness.executions == 2)
        #expect(harness.maxConcurrent == 1)
        #expect(r1 == "v1")
        #expect(r2 == "v4")
        #expect(r3 == "v4")
        #expect(r4 == "v4")
    }

    @Test func resetsCleanlyAfterReturningToIdle() async {
        let coalescer = SerialAsyncCoalescer<String>()
        let first = await coalescer.run { "first" }
        let second = await coalescer.run { "second" }
        #expect(first == "first")
        #expect(second == "second")
    }

    @Test func callerCancellationDoesNotCancelInFlightOrFollowUpPass() async {
        let coalescer = SerialAsyncCoalescer<String>()
        let harness = CoalescerTestState()

        let caller1 = Task { @MainActor in
            await coalescer.run {
                harness.signalPassOneStarted()
                await harness.waitForRelease()
                harness.passOneCancelled = Task.isCancelled
                return "pass1"
            }
        }

        await harness.waitForPassOneStart()

        let cancelledCaller = Task { @MainActor in
            harness.enqueuedCallers += 1
            return await coalescer.run {
                harness.followUpRan = true
                return "pass2"
            }
        }
        cancelledCaller.cancel()

        while harness.enqueuedCallers < 1 {
            await Task.yield()
        }
        await Task.yield()
        harness.release()

        let r1 = await caller1.value
        let r2 = await cancelledCaller.value

        #expect(r1 == "pass1")
        #expect(r2 == "pass2")
        #expect(harness.passOneCancelled == false)
        #expect(harness.followUpRan)
    }

    @Test func releasesAfterMidFlightDeallocationAndStillResumesWaiter() async {
        let harness = CoalescerTestState()
        weak var weakCoalescer: SerialAsyncCoalescer<String>?

        let waiter: Task<String, Never> = {
            let local = SerialAsyncCoalescer<String>()
            weakCoalescer = local
            return Task { @MainActor in
                await local.run {
                    harness.signalPassOneStarted()
                    await harness.waitForRelease()
                    return "done"
                }
            }
        }()

        await harness.waitForPassOneStart()
        #expect(weakCoalescer != nil)

        harness.release()

        let result = await waiter.value
        #expect(result == "done")

        for attempt in 0..<200 where weakCoalescer != nil {
            await Task.yield()
            if attempt >= 20 && weakCoalescer != nil {
                try? await Task.sleep(for: .milliseconds(1))
            }
        }
        #expect(weakCoalescer == nil)
    }
}

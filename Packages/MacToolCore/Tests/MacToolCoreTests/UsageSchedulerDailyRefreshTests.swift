import Foundation
import MacToolCore
import XCTest

final class UsageSchedulerDailyRefreshTests: XCTestCase {
    func testDisplaySleepKeepsMorningRefreshWithoutPolling() async throws {
        let base = try XCTUnwrap(Calendar.current.date(bySettingHour: 6, minute: 59, second: 59, of: Date()))
        let clock = SchedulerMutableClock(base)
        let wait = DailyRefreshTestWait()
        let message = XCTestExpectation(description: "07:00 model message before usage lookup")
        message.assertForOverFulfill = true
        let startup = XCTestExpectation(description: "Startup refresh completed")
        let codex = SchedulerMockUsageProvider(
            id: .codex,
            result: .success(UsageSnapshot(provider: .codex, fetchedAt: base))
        )
        let scheduler = UsageScheduler(
            providers: [codex],
            store: nil,
            nowProvider: { clock.now() },
            dailyRefreshSleep: { try await wait.sleep(for: $0) },
            morningRequest: {
                let count = await codex.fetchCount
                XCTAssertEqual(count, 1)
                message.fulfill()
                return true
            },
            onReloadWidgets: {
                if clock.now() == base {
                    startup.fulfill()
                }
            }
        )
        await scheduler.start()
        await fulfillment(of: [startup, wait.morning], timeout: 2)
        await scheduler.pausePollingOnly()
        await scheduler.performScheduledRefresh()
        let before = await codex.fetchCount
        XCTAssertEqual(before, 1)

        clock.advance(by: 1)
        wait.firstTick.yield()
        await fulfillment(of: [message, wait.midday], timeout: 2)
        let after = await codex.fetchCount
        XCTAssertEqual(after, 2)
        await scheduler.stop()
    }

    func testWakeWithDisplayOffRestartsOnlyDailyRefresh() async throws {
        let base = try XCTUnwrap(Calendar.current.date(bySettingHour: 6, minute: 59, second: 58, of: Date()))
        let clock = SchedulerMutableClock(base)
        let wait = DailyRefreshTestWait()
        let codex = SchedulerMockUsageProvider(
            id: .codex,
            result: .success(UsageSnapshot(provider: .codex, fetchedAt: base))
        )
        let scheduler = UsageScheduler(
            providers: [codex],
            store: nil,
            nowProvider: { clock.now() },
            dailyRefreshSleep: { try await wait.sleep(for: $0) }
        )
        await scheduler.pausePollingOnly()
        await fulfillment(of: [wait.replayedMorning], timeout: 2)
        await scheduler.pause()
        await fulfillment(of: [wait.cancelledTwoSecondWait], timeout: 2)

        clock.advance(by: 1)
        await scheduler.pausePollingOnly()
        await fulfillment(of: [wait.morning], timeout: 2)
        let before = await codex.fetchCount
        XCTAssertEqual(before, 0)
        clock.advance(by: 1)
        wait.firstTick.yield()
        await fulfillment(of: [wait.midday], timeout: 2)
        let after = await codex.fetchCount
        XCTAssertEqual(after, 1)
        await scheduler.stop()
    }

    func testDailyRefreshMergesWithAnActiveBatchAndRunsAfterACompletedBatch() async throws {
        let calendar = Calendar.autoupdatingCurrent
        let baseDate = try XCTUnwrap(calendar.date(bySettingHour: 6, minute: 59, second: 59, of: Date()))
        let clock = SchedulerMutableClock(baseDate)
        let manualFetchBegan = XCTestExpectation(description: "Manual full refresh is in progress")
        let morningWait = XCTestExpectation(description: "Waiting for 07:00")
        let middayWait = XCTestExpectation(description: "Morning refresh merged and scheduled 12:30")
        let middayRefresh = XCTestExpectation(description: "12:30 refreshed the widgets")
        let (ticks, tick) = AsyncStream<Void>.makeStream()
        let codex = SchedulerSuspendedUsageProvider { manualFetchBegan.fulfill() }
        let cursor = SchedulerMockUsageProvider(
            id: .cursor,
            result: .success(UsageSnapshot(provider: .cursor, fetchedAt: baseDate))
        )
        let scheduler = UsageScheduler(
            providers: [codex, cursor],
            store: nil,
            nowProvider: { clock.now() },
            dailyRefreshSleep: { duration in
                if duration == .seconds(1) {
                    morningWait.fulfill()
                } else if duration == .seconds(19800), clock.now() == baseDate.addingTimeInterval(1) {
                    middayWait.fulfill()
                }
                var iterator = ticks.makeAsyncIterator()
                _ = await iterator.next()
                try Task.checkCancellation()
            },
            onReloadWidgets: {
                if clock.now() == baseDate.addingTimeInterval(19801) {
                    middayRefresh.fulfill()
                }
            }
        )
        let manualRefresh = Task { await scheduler.refreshNow() }
        await fulfillment(of: [manualFetchBegan], timeout: 2)
        await scheduler.start()
        await fulfillment(of: [morningWait], timeout: 2)

        clock.advance(by: 1)
        tick.yield()
        await fulfillment(of: [middayWait], timeout: 2)
        await codex.finishFirstFetch()
        await manualRefresh.value
        let morningFetches = await cursor.fetchCount
        XCTAssertEqual(morningFetches, 1)

        clock.advance(by: 19800)
        tick.yield()
        await fulfillment(of: [middayRefresh], timeout: 2)
        let middayFetches = await cursor.fetchCount
        XCTAssertEqual(middayFetches, 2)
        await scheduler.stop()
    }

    func testRewindingTheClockDoesNotRefreshTheSameSlotAgain() async throws {
        let calendar = Calendar.current
        let baseDate = try XCTUnwrap(calendar.date(bySettingHour: 6, minute: 59, second: 59, of: Date()))
        let clock = SchedulerMutableClock(baseDate)
        let inFlight = XCTestExpectation(description: "Manual refresh is in progress")
        let clockWait = DailyRefreshTestWait()
        let codex = SchedulerSuspendedUsageProvider { inFlight.fulfill() }
        let cursor = SchedulerMockUsageProvider(
            id: .cursor,
            result: .success(UsageSnapshot(provider: .cursor, fetchedAt: baseDate))
        )
        let scheduler = UsageScheduler(
            providers: [codex, cursor],
            store: nil,
            nowProvider: { clock.now() },
            dailyRefreshSleep: { try await clockWait.sleep(for: $0) }
        )
        let manualRefresh = Task { await scheduler.refreshNow() }
        await fulfillment(of: [inFlight], timeout: 2)
        await scheduler.start()
        await fulfillment(of: [clockWait.morning], timeout: 2)
        clock.advance(by: 1)
        clockWait.firstTick.yield()
        await fulfillment(of: [clockWait.midday], timeout: 2)
        await codex.finishFirstFetch()
        await manualRefresh.value

        clock.advance(by: -2)
        await scheduler.systemClockDidChange()
        await fulfillment(of: [clockWait.replayedMorning], timeout: 2)
        clock.advance(by: 3)
        clockWait.secondTick.yield()
        await fulfillment(of: [clockWait.middayAfterRewind], timeout: 2)

        let fetches = await cursor.fetchCount
        XCTAssertEqual(fetches, 1)
        await scheduler.stop()
    }
}

private final class DailyRefreshTestWait: Sendable {
    let morning = XCTestExpectation(description: "Waiting one second for 07:00")
    let midday = XCTestExpectation(description: "Waiting for 12:30")
    let cancelledTwoSecondWait = XCTestExpectation(description: "Daily wait cancelled by sleep")
    let replayedMorning = XCTestExpectation(description: "Waiting two seconds for 07:00 after clock rewind")
    let middayAfterRewind = XCTestExpectation(description: "Waiting for 12:30 after clock rewind")
    let (firstSleep, firstTick) = AsyncStream<Void>.makeStream()
    let (secondSleep, secondTick) = AsyncStream<Void>.makeStream()

    func sleep(for duration: Duration) async throws {
        switch duration {
        case .seconds(1):
            morning.fulfill()
            var iterator = firstSleep.makeAsyncIterator()
            _ = await iterator.next()
        case .seconds(2):
            replayedMorning.fulfill()
            var iterator = secondSleep.makeAsyncIterator()
            _ = await iterator.next()
            if Task.isCancelled {
                cancelledTwoSecondWait.fulfill()
            }
        case .seconds(19800):
            midday.fulfill()
            try await Task.sleep(for: duration)
        case .seconds(19799):
            middayAfterRewind.fulfill()
            try await Task.sleep(for: duration)
        default:
            XCTFail("Unexpected wait: \(duration)")
            throw CancellationError()
        }
        try Task.checkCancellation()
    }
}

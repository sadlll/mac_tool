import Foundation
import MacToolCore
import XCTest

final class UsageSchedulerDailyRefreshTests: XCTestCase {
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
}

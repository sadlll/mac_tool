import Foundation
@testable import MacToolCore
import XCTest

final class AdaptivePollingTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 100_000)

    private func snapshot(_ usage: Double) -> UsageSnapshot {
        UsageSnapshot(
            provider: .cursor, fetchedAt: start,
            primaryWindow: QuotaWindow(id: "total", label: "总量", usedPercentage: 90),
            additionalWindows: [QuotaWindow(id: "extra", label: "额外", usedPercentage: usage)]
        )
    }

    func testManualConsumptionAcceleratesOnlyOneProviderAndExpiresAfterTenMinutes() async {
        let clock = SchedulerMutableClock(start)
        let cursor = SchedulerMockUsageProvider(id: .cursor, result: .success(snapshot(10)))
        let codex = SchedulerMockUsageProvider(id: .codex, result: .success(
            UsageSnapshot(provider: .codex, fetchedAt: start)
        ))
        let scheduler = UsageScheduler(providers: [cursor, codex], store: nil, nowProvider: { clock.now() })
        await scheduler.refreshNow()
        await cursor.setResult(.success(snapshot(11)))
        await scheduler.refreshProvider(.cursor)
        for minute in 1 ... 15 {
            clock.advance(by: 60)
            await scheduler.performDueRefresh()
            let cursorCount = await cursor.fetchCount
            let codexCount = await codex.fetchCount
            XCTAssertEqual(cursorCount, 2 + min(minute, 10) + (minute == 15 ? 1 : 0))
            XCTAssertEqual(codexCount, 1 + minute / 5)
        }
    }

    func testNewConsumptionExtendsActivityButRecoveryDoesNot() {
        var polling = AdaptivePolling()
        polling.observe(snapshot(10), previous: nil, at: start)
        polling.observe(snapshot(5), previous: snapshot(10), at: start)
        polling.schedule(.cursor, at: start, retryAt: nil)
        XCTAssertEqual(polling.delay(at: start), 300)
        polling.observe(snapshot(6), previous: snapshot(5), at: start)
        polling.observe(snapshot(7), previous: snapshot(6), at: start.addingTimeInterval(540))
        let wake = start.addingTimeInterval(660)
        polling.observe(snapshot(0), previous: snapshot(7), at: wake)
        polling.schedule(.cursor, at: wake, retryAt: nil)
        XCTAssertEqual(polling.delay(at: wake), 60)
        let later = start.addingTimeInterval(1140)
        polling.schedule(.cursor, at: later, retryAt: nil)
        XCTAssertEqual(polling.delay(at: later), 300)
    }

    func testModelBucketsMatchByIDAndRespectBackoffAndLogout() {
        func models(_ values: [(String, Double)]) -> UsageSnapshot {
            UsageSnapshot(provider: .antigravity, fetchedAt: start, modelQuotas: values.map {
                ModelQuota(id: $0.0, modelName: $0.0, remainingPercentage: $0.1)
            })
        }
        var polling = AdaptivePolling()
        let first = models([("mock-a", 70), ("mock-b", 40)])
        let second = models([("mock-b", 40), ("mock-a", 70), ("mock-c", 10)])
        polling.observe(second, previous: first, at: start)
        polling.schedule(.antigravity, at: start, retryAt: nil)
        XCTAssertEqual(polling.delay(at: start), 300)
        polling.observe(models([("mock-a", 69)]), previous: second, at: start)
        polling.schedule(.antigravity, at: start, retryAt: nil)
        XCTAssertEqual(polling.delay(at: start), 60)
        polling.schedule(.antigravity, at: start, retryAt: start.addingTimeInterval(120))
        XCTAssertEqual(polling.delay(at: start), 120)
        polling.clear(.antigravity, at: start)
        XCTAssertEqual(polling.delay(at: start), 300)
    }
}

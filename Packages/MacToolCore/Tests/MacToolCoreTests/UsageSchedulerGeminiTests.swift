import Foundation
import MacToolCore
import XCTest

final class UsageSchedulerGeminiTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUpWithError() throws {
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-tool-scheduler-gemini-tests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        if let tempDirectory, FileManager.default.fileExists(atPath: tempDirectory.path) {
            try FileManager.default.removeItem(at: tempDirectory)
        }
    }

    func testGeminiMissingSkipsFetchAndUnauthorizedEntersBackoff() async {
        let baseDate = Date(timeIntervalSince1970: 1_796_560_000)
        let clock = SchedulerMutableClock(baseDate)
        let codexSnapshot = UsageSnapshot(
            provider: .codex,
            fetchedAt: baseDate,
            planName: "Plus",
            primaryWindow: QuotaWindow(id: "session_5h", label: "5 小时会话", usedPercentage: 25)
        )
        let geminiSnapshot = UsageSnapshot(
            provider: .gemini,
            fetchedAt: baseDate,
            planName: "Pro",
            primaryWindow: QuotaWindow(id: "session_5h", label: "5 小时会话", usedPercentage: 40)
        )

        let codexProvider = SchedulerMockUsageProvider(id: .codex, result: .success(codexSnapshot))
        let geminiProvider = SchedulerMockUsageProvider(id: .gemini, status: .missing, result: .success(geminiSnapshot))
        let scheduler = UsageScheduler(
            providers: [codexProvider, geminiProvider],
            store: nil,
            backoffPolicy: RetryBackoffPolicy(baseDelay: 30, maxDelay: 1800),
            nowProvider: { clock.now() }
        )

        await scheduler.performScheduledRefresh()
        let fetchCountWhenMissing = await geminiProvider.fetchCount
        XCTAssertEqual(fetchCountWhenMissing, 0)
        let missingState = await scheduler.currentState()
        XCTAssertEqual(missingState.providers[.gemini]?.credentialStatus, .missing)
        XCTAssertNil(missingState.providers[.gemini]?.lastError)
        XCTAssertEqual(missingState.providers[.codex]?.snapshot, codexSnapshot)

        await geminiProvider.setStatus(.available(source: "mac_tool 钥匙串"))
        await scheduler.performScheduledRefresh()
        await geminiProvider.setResult(.failure(ProviderError.unauthorized))
        await scheduler.performScheduledRefresh()

        let expiredState = await scheduler.currentState()
        XCTAssertEqual(expiredState.providers[.gemini]?.snapshot, geminiSnapshot)
        XCTAssertEqual(expiredState.providers[.gemini]?.lastError, .unauthorized)
        XCTAssertEqual(expiredState.providers[.gemini]?.consecutiveFailures, 1)
        XCTAssertEqual(expiredState.providers[.gemini]?.nextRetryAt, baseDate.addingTimeInterval(30))

        clock.advance(by: 10)
        await scheduler.performScheduledRefresh()
        let fetchCountDuringBackoff = await geminiProvider.fetchCount
        XCTAssertEqual(fetchCountDuringBackoff, 2)
    }

    func testRefreshProviderAndClearProviderStateForGemini() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_796_560_000)
        let store = SnapshotStore(directoryURL: tempDirectory)
        let recorder = SchedulerEventRecorder()
        let codexSnapshot = UsageSnapshot(provider: .codex, fetchedAt: baseDate)
        let geminiSnapshot = UsageSnapshot(
            provider: .gemini,
            fetchedAt: baseDate,
            planName: "Pro",
            primaryWindow: QuotaWindow(id: "session_5h", label: "5 小时会话", usedPercentage: 85)
        )

        let codexProvider = SchedulerMockUsageProvider(id: .codex, result: .success(codexSnapshot))
        let geminiProvider = SchedulerMockUsageProvider(id: .gemini, result: .success(geminiSnapshot))
        let scheduler = UsageScheduler(
            providers: [codexProvider, geminiProvider],
            store: store,
            nowProvider: { baseDate },
            onAlert: { event in await recorder.recordAlert(event) },
            onReloadWidgets: { await recorder.recordWidgetReload() }
        )

        try await store.save(codexSnapshot)
        await scheduler.refreshProvider(.gemini)
        let savedGemini = try await store.load(for: .gemini)
        XCTAssertEqual(savedGemini, geminiSnapshot)
        let alerts = await recorder.alerts
        XCTAssertEqual(alerts.first?.provider, .gemini)

        let reloadsBeforeClear = await recorder.widgetReloadCount
        await geminiProvider.setStatus(.missing)
        await scheduler.clearProviderState(for: .gemini)

        let clearedState = await scheduler.currentState()
        XCTAssertEqual(clearedState.providers[.gemini]?.credentialStatus, .missing)
        XCTAssertNil(clearedState.providers[.gemini]?.snapshot)
        XCTAssertNil(clearedState.providers[.gemini]?.lastError)
        let cachedGeminiAfterClear = try await store.load(for: .gemini)
        XCTAssertNil(cachedGeminiAfterClear)
        let cachedCodexAfterClear = try await store.load(for: .codex)
        XCTAssertEqual(cachedCodexAfterClear, codexSnapshot)
        let reloadsAfterClear = await recorder.widgetReloadCount
        XCTAssertEqual(reloadsAfterClear, reloadsBeforeClear + 1)
    }

    func testClearProviderStateDuringInFlightFetchDiscardsStaleSnapshotAndDoesNotResave() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_796_560_000)
        let store = SnapshotStore(directoryURL: tempDirectory)
        let recorder = SchedulerEventRecorder()
        let began = XCTestExpectation(description: "Gemini fetch in flight")
        let staleSnapshot = UsageSnapshot(
            provider: .gemini,
            fetchedAt: baseDate,
            planName: "Pro",
            primaryWindow: QuotaWindow(id: "session_5h", label: "5 小时会话", usedPercentage: 90)
        )
        let geminiProvider = SchedulerSuspendedUsageProvider(
            id: .gemini,
            honorsCancellation: false,
            snapshotToReturn: staleSnapshot
        ) {
            began.fulfill()
        }
        let scheduler = UsageScheduler(
            providers: [geminiProvider],
            store: store,
            nowProvider: { baseDate },
            onAlert: { event in await recorder.recordAlert(event) },
            onReloadWidgets: { await recorder.recordWidgetReload() }
        )

        let inFlightRefresh = Task { await scheduler.refreshNow() }
        await fulfillment(of: [began], timeout: 2)

        await geminiProvider.setStatus(.missing)
        await scheduler.clearProviderState(for: .gemini)

        await geminiProvider.finishFirstFetch()
        await inFlightRefresh.value

        let finalState = await scheduler.currentState()
        XCTAssertEqual(finalState.providers[.gemini]?.credentialStatus, .missing)
        XCTAssertNil(finalState.providers[.gemini]?.snapshot)
        XCTAssertNil(finalState.providers[.gemini]?.lastError)
        XCTAssertNil(finalState.providers[.gemini]?.lastErrorMessage)
        XCTAssertFalse(finalState.isRefreshing)

        let cachedGemini = try await store.load(for: .gemini)
        XCTAssertNil(cachedGemini)
        let alerts = await recorder.alerts
        XCTAssertTrue(alerts.isEmpty)
    }

    func testConcurrentRefreshProviderCallsAreSerialized() async {
        let began = XCTestExpectation(description: "First single-provider refresh started")
        let geminiProvider = SchedulerSuspendedUsageProvider(id: .gemini, honorsCancellation: false) {
            began.fulfill()
        }
        let scheduler = UsageScheduler(providers: [geminiProvider], store: nil)

        let first = Task { await scheduler.refreshProvider(.gemini) }
        await fulfillment(of: [began], timeout: 2)

        let second = Task { await scheduler.refreshProvider(.gemini) }
        await Task.yield()
        await geminiProvider.finishFirstFetch()

        await first.value
        await second.value

        let maxConcurrent = await geminiProvider.maxConcurrentFetches
        XCTAssertEqual(maxConcurrent, 1)
    }
}

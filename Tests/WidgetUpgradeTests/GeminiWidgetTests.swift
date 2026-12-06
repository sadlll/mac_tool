import Foundation
import MacToolCore
import WidgetKit
import XCTest

final class GeminiWidgetTests: XCTestCase {
    private let start = Date(timeIntervalSinceReferenceDate: 100_000)

    func testGeminiWidgetConfigurationIntentDefaultsToRingAndSupportsBar() {
        let intent = GeminiWidgetConfigurationIntent()
        XCTAssertEqual(intent.style, .ring)

        intent.style = .bar
        XCTAssertEqual(intent.style, .bar)
        XCTAssertEqual(WidgetStyleHelper.symbolName(for: .gemini), "sparkle")
    }

    func testGeminiEntryShowsFiveHourAndWeeklyWindowsWithoutBillingSummaryCrowding() {
        let snapshot = makeGeminiSnapshot(
            planName: "Pro",
            fiveHourUsed: 32,
            fiveHourReset: start.addingTimeInterval(7200),
            weeklyUsed: 15,
            weeklyReset: start.addingTimeInterval(86400 * 3),
            additionalWindows: [QuotaWindow(id: "overage_promo", label: "升级提示", usedPercentage: 0)],
            billingSummary: "额外 AI Credits 剩余 2400"
        )

        for style in [WidgetDisplayStyle.ring, .bar] {
            let entry = ProviderQuotaEntry(date: start, provider: .gemini, snapshot: snapshot, style: style)

            XCTAssertEqual(entry.isolatedSnapshot?.planName, "Pro")
            XCTAssertEqual(entry.visibleWindows.map(\.id), ["session_5h", "weekly"])
            XCTAssertEqual(entry.visibleWindows.map(\.remainingPercentage), [68, 85])

            for family in [WidgetFamily.systemSmall, .systemMedium] {
                let titles = entry.visibleWindows.map { entry.shortWindowTitle($0, in: family) }
                XCTAssertEqual(titles, ["5 小时", "周额度"])
                for window in entry.visibleWindows {
                    XCTAssertTrue(
                        entry.showsReset(for: window, in: family, windowCount: entry.visibleWindows.count)
                    )
                }
            }
        }
    }

    func testGeminiEntryIsolatesMismatchedProviderSnapshot() {
        let codexSnapshot = UsageSnapshot(
            provider: .codex,
            fetchedAt: start,
            planName: "Plus",
            primaryWindow: QuotaWindow(
                id: "session_5h",
                label: "5 小时会话",
                usedPercentage: 45,
                resetAt: start.addingTimeInterval(600)
            ),
            secondaryWindow: QuotaWindow(
                id: "weekly",
                label: "周额度",
                usedPercentage: 20,
                resetAt: start.addingTimeInterval(86400)
            )
        )

        let mismatchedEntry = ProviderQuotaEntry(
            date: start,
            provider: .gemini,
            snapshot: codexSnapshot,
            style: .ring
        )
        XCTAssertNil(mismatchedEntry.isolatedSnapshot)
        XCTAssertTrue(mismatchedEntry.visibleWindows.isEmpty)
        XCTAssertEqual(mismatchedEntry.timeline(family: .systemSmall).entries.count, 1)

        let emptyEntry = ProviderQuotaEntry(date: start, provider: .gemini, snapshot: nil, style: .bar)
        XCTAssertNil(emptyEntry.isolatedSnapshot)
        XCTAssertTrue(emptyEntry.visibleWindows.isEmpty)
        XCTAssertEqual(emptyEntry.timeline(family: .systemMedium).entries.count, 1)
    }

    func testGeminiTimelineSchedulesSubHourCountdownAndKeepsWeeklyDate() {
        let fiveHourReset = start.addingTimeInterval(550) // 9 分 10 秒 -> 0:09
        let weeklyReset = start.addingTimeInterval(86400 * 3)
        let snapshot = makeGeminiSnapshot(
            planName: "Ultra",
            fiveHourUsed: 82,
            fiveHourReset: fiveHourReset,
            weeklyUsed: 12,
            weeklyReset: weeklyReset
        )
        let entry = ProviderQuotaEntry(date: start, provider: .gemini, snapshot: snapshot, style: .ring)

        guard case let .countdown(initialDuration) = entry.resetTime(endingAt: fiveHourReset) else {
            return XCTFail("Expected <1h Gemini 5h window to render as countdown")
        }
        XCTAssertEqual(WidgetResetSchedule.format.format(initialDuration), "0:09")
        XCTAssertEqual(entry.resetTime(endingAt: weeklyReset), .date(weeklyReset))

        for family in [WidgetFamily.systemSmall, .systemMedium] {
            let timeline = entry.timeline(family: family)
            XCTAssertEqual(timeline.policy, .never)
            // 初始条目 + 9 个分钟整点切换 + 1 个到期清除条目 = 11
            XCTAssertEqual(timeline.entries.count, 11)

            let firstTick = timeline.entries[1]
            XCTAssertEqual(firstTick.date, start.addingTimeInterval(11))
            guard case let .countdown(tickDuration) = firstTick.resetTime(endingAt: fiveHourReset) else {
                return XCTFail("Expected countdown on minute tick")
            }
            XCTAssertEqual(WidgetResetSchedule.format.format(tickDuration), "0:08")
            XCTAssertEqual(firstTick.resetTime(endingAt: weeklyReset), .date(weeklyReset))

            let expiredEntry = timeline.entries[timeline.entries.count - 1]
            XCTAssertEqual(expiredEntry.date, fiveHourReset)
            XCTAssertNil(expiredEntry.resetTime(endingAt: fiveHourReset))
            XCTAssertEqual(expiredEntry.resetTime(endingAt: weeklyReset), .date(weeklyReset))
        }
    }

    func testGeminiTimelineAvoidsExtraEntriesWhenResetsAreOverOneHourAway() {
        let fiveHourReset = start.addingTimeInterval(3601)
        let weeklyReset = start.addingTimeInterval(86400 * 5)
        let snapshot = makeGeminiSnapshot(
            planName: "Free",
            fiveHourUsed: 10,
            fiveHourReset: fiveHourReset,
            weeklyUsed: 5,
            weeklyReset: weeklyReset
        )
        let entry = ProviderQuotaEntry(date: start, provider: .gemini, snapshot: snapshot, style: .bar)

        XCTAssertEqual(entry.resetTime(endingAt: fiveHourReset), .date(fiveHourReset))
        XCTAssertEqual(entry.resetTime(endingAt: weeklyReset), .date(weeklyReset))
        XCTAssertEqual(entry.timeline(family: .systemSmall).entries.count, 1)
        XCTAssertEqual(entry.timeline(family: .systemMedium).entries.count, 1)
    }

    func testGeminiReadOnlySnapshotReaderToEntryAndSignOutFallback() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gemini-widget-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SnapshotStore(directoryURL: tempDir)
        let reader = ReadOnlySnapshotReader(directoryURL: tempDir)
        let fiveHourReset = start.addingTimeInterval(360) // 6 分钟 -> 0:06
        let codexSnapshot = UsageSnapshot(
            provider: .codex,
            fetchedAt: start,
            planName: "Plus",
            primaryWindow: QuotaWindow(id: "session_5h", label: "5 小时会话", usedPercentage: 90)
        )
        let geminiSnapshot = makeGeminiSnapshot(
            planName: "Plus",
            fiveHourUsed: 100,
            fiveHourReset: fiveHourReset,
            weeklyUsed: 0,
            weeklyReset: start.addingTimeInterval(86400 * 4),
            billingSummary: "额外 AI Credits 剩余 500"
        )

        try await store.save(codexSnapshot)
        try await store.save(geminiSnapshot)

        let readGemini = reader.snapshot(for: .gemini)
        XCTAssertEqual(readGemini, geminiSnapshot)

        let entry = ProviderQuotaEntry(date: start, provider: .gemini, snapshot: readGemini, style: .ring)
        XCTAssertEqual(entry.isolatedSnapshot?.planName, "Plus")
        XCTAssertEqual(entry.visibleWindows.map(\.remainingPercentage), [0, 100])
        guard case let .countdown(duration) = entry.resetTime(endingAt: fiveHourReset) else {
            return XCTFail("Expected countdown for 6-minute Gemini 5h reset")
        }
        XCTAssertEqual(WidgetResetSchedule.format.format(duration), "0:06")

        // 模拟退出登录移除 Gemini 快照后，读取器返回 nil，条目降级为空快照状态，且不影响 Codex。
        try await store.remove(for: .gemini)
        XCTAssertNil(reader.snapshot(for: .gemini))
        XCTAssertEqual(reader.snapshot(for: .codex), codexSnapshot)

        let signedOutEntry = ProviderQuotaEntry(
            date: start,
            provider: .gemini,
            snapshot: reader.snapshot(for: .gemini),
            style: .ring
        )
        XCTAssertNil(signedOutEntry.isolatedSnapshot)
        XCTAssertTrue(signedOutEntry.visibleWindows.isEmpty)
    }

    private func makeGeminiSnapshot(
        planName: String,
        fiveHourUsed: Double,
        fiveHourReset: Date,
        weeklyUsed: Double,
        weeklyReset: Date,
        additionalWindows: [QuotaWindow] = [],
        billingSummary: String? = nil
    ) -> UsageSnapshot {
        UsageSnapshot(
            provider: .gemini,
            fetchedAt: start,
            planName: planName,
            primaryWindow: QuotaWindow(
                id: "session_5h",
                label: "5 小时会话",
                usedPercentage: fiveHourUsed,
                resetAt: fiveHourReset
            ),
            secondaryWindow: QuotaWindow(
                id: "weekly",
                label: "周额度",
                usedPercentage: weeklyUsed,
                resetAt: weeklyReset
            ),
            additionalWindows: additionalWindows,
            billingSummary: billingSummary
        )
    }
}

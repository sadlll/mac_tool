import Foundation
import MacToolCore
import XCTest

final class SnapshotStoreTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUpWithError() throws {
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-tool-tests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        if let tempDirectory, FileManager.default.fileExists(atPath: tempDirectory.path) {
            try FileManager.default.removeItem(at: tempDirectory)
        }
    }

    func testSaveLoadAndReadOnlyReaderIsolateProviders() async throws {
        let store = SnapshotStore(directoryURL: tempDirectory)
        let fetchedAt = Date(timeIntervalSince1970: 1_700_000_000)

        let codexSnapshot = UsageSnapshot(
            provider: .codex,
            fetchedAt: fetchedAt,
            planName: "Plus",
            primaryWindow: QuotaWindow(id: "session_5h", label: "5 小时会话", usedPercentage: 35)
        )
        let cursorSnapshot = UsageSnapshot(
            provider: .cursor,
            fetchedAt: fetchedAt,
            planName: "Pro",
            billingSummary: "120 / 500 次请求"
        )
        let geminiSnapshot = UsageSnapshot(
            provider: .gemini,
            fetchedAt: fetchedAt,
            planName: "Pro",
            primaryWindow: QuotaWindow(id: "session_5h", label: "5 小时会话", usedPercentage: 15),
            secondaryWindow: QuotaWindow(id: "weekly", label: "周额度", usedPercentage: 4),
            billingSummary: "额外 AI Credits 剩余 2400"
        )

        try await store.save(codexSnapshot)
        try await store.save(cursorSnapshot)
        try await store.save(geminiSnapshot)

        let loadedCodex = try await store.load(for: .codex)
        let loadedCursor = try await store.load(for: .cursor)
        let loadedAgy = try await store.load(for: .antigravity)
        let loadedGemini = try await store.load(for: .gemini)

        XCTAssertEqual(loadedCodex, codexSnapshot)
        XCTAssertEqual(loadedCursor, cursorSnapshot)
        XCTAssertNil(loadedAgy)
        XCTAssertEqual(loadedGemini, geminiSnapshot)

        let reader = ReadOnlySnapshotReader(directoryURL: tempDirectory)
        XCTAssertEqual(reader.snapshot(for: .codex), codexSnapshot)
        XCTAssertEqual(reader.snapshot(for: .cursor), cursorSnapshot)
        XCTAssertNil(reader.snapshot(for: .antigravity))
        XCTAssertEqual(reader.snapshot(for: .gemini), geminiSnapshot)

        let rawGeminiJSON = try String(
            contentsOf: tempDirectory.appendingPathComponent("gemini.json"),
            encoding: .utf8
        )
        XCTAssertFalse(rawGeminiJSON.contains("__Secure-1PSID"))
        XCTAssertFalse(rawGeminiJSON.contains("cookie"))

        try await store.remove(for: .codex)
        let afterRemove = try await store.load(for: .codex)
        XCTAssertNil(afterRemove)
        let geminiAfterCodexRemove = try await store.load(for: .gemini)
        XCTAssertEqual(geminiAfterCodexRemove, geminiSnapshot)
    }

    func testProviderIDOrderAndDisplayNames() {
        XCTAssertEqual(ProviderID.allCases, [.codex, .antigravity, .cursor, .gemini])
        XCTAssertEqual(ProviderID.gemini.displayName, "Gemini")
    }

    func testReadOnlyReaderRejectsCrossProviderAndCorruptGeminiSnapshot() async throws {
        let store = SnapshotStore(directoryURL: tempDirectory)
        let fetchedAt = Date(timeIntervalSince1970: 1_765_000_000)
        let fiveHourReset = fetchedAt.addingTimeInterval(540)
        let weeklyReset = fetchedAt.addingTimeInterval(86400 * 3)

        let codexSnapshot = UsageSnapshot(
            provider: .codex,
            fetchedAt: fetchedAt,
            planName: "Plus",
            primaryWindow: QuotaWindow(
                id: "session_5h",
                label: "5 小时会话",
                usedPercentage: 40,
                resetAt: fiveHourReset
            )
        )
        try await store.save(codexSnapshot)

        // 模拟 gemini.json 意外写入其他 Provider 数据：只读读取器必须拒绝跨服务污染。
        let codexFile = tempDirectory.appendingPathComponent("codex.json")
        let geminiFile = tempDirectory.appendingPathComponent("gemini.json")
        try FileManager.default.copyItem(at: codexFile, to: geminiFile)

        let reader = ReadOnlySnapshotReader(directoryURL: tempDirectory)
        XCTAssertNil(reader.snapshot(for: .gemini))
        XCTAssertEqual(reader.snapshot(for: .codex), codexSnapshot)

        // 损坏的 JSON 也应安全降级为 nil，不崩溃。
        try Data("{invalid json".utf8).write(to: geminiFile, options: [.atomic])
        XCTAssertNil(reader.snapshot(for: .gemini))

        // 保存合法的 Gemini 快照后正常读取双窗口与重置时间。
        let geminiSnapshot = UsageSnapshot(
            provider: .gemini,
            fetchedAt: fetchedAt,
            planName: "Pro",
            primaryWindow: QuotaWindow(
                id: "session_5h",
                label: "5 小时会话",
                usedPercentage: 25,
                resetAt: fiveHourReset
            ),
            secondaryWindow: QuotaWindow(
                id: "weekly",
                label: "周额度",
                usedPercentage: 10,
                resetAt: weeklyReset
            ),
            billingSummary: "额外 AI Credits 剩余 2400"
        )
        try await store.save(geminiSnapshot)
        XCTAssertEqual(reader.snapshot(for: .gemini), geminiSnapshot)

        // 退出登录清除 Gemini 快照后仅 Gemini 变空，不影响其他服务。
        try await store.remove(for: .gemini)
        XCTAssertNil(reader.snapshot(for: .gemini))
        XCTAssertEqual(reader.snapshot(for: .codex), codexSnapshot)
    }
}

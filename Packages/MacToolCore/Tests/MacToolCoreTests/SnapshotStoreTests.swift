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
}

import Foundation
import MacToolCore
import XCTest

final class GeminiWebLoginIntegrationTests: XCTestCase {
    func testWebLoginEndToEndIntegratesWithSchedulerAndSnapshotStore() async throws {
        let harness = try makeHarness()
        defer { try? FileManager.default.removeItem(at: harness.tempDir) }

        // 1. 初始未登录：调度器不发请求
        await harness.scheduler.performScheduledRefresh()
        let initialState = await harness.scheduler.currentState()
        XCTAssertEqual(initialState.providers[.gemini]?.credentialStatus, .missing)
        XCTAssertNil(initialState.providers[.gemini]?.snapshot)

        // 2. 完成网页登录：写入会话并立即返回 .completed，销毁窗口后再触发异步刷新与共享快照同步
        let attemptID = await harness.coordinator.beginLogin()
        let result = try await harness.coordinator.evaluateNavigation(
            url: URL(string: "https://gemini.google.com/usage"),
            cookies: [
                makeTestCookie(name: "__Secure-1PSID", value: "fake-psid-e2e", domain: ".google.com", path: "/"),
                makeTestCookie(name: "__Secure-1PSIDTS", value: "fake-ts-e2e", domain: "gemini.google.com", path: "/"),
            ],
            attemptID: attemptID
        )
        XCTAssertEqual(result, .completed)
        let reloadsBeforeRefresh = await harness.widgetReloads.refreshCount
        XCTAssertEqual(reloadsBeforeRefresh, 0)

        await harness.coordinator.refreshAfterLogin()
        let syncedState = await harness.scheduler.currentState()
        XCTAssertEqual(syncedState.providers[.gemini]?.snapshot?.planName, "Pro")
        XCTAssertEqual(syncedState.providers[.gemini]?.snapshot?.primaryWindow?.id, "session_5h")
        let cachedAfterLogin = try await harness.snapshotStore.load(for: .gemini)
        XCTAssertEqual(cachedAfterLogin?.planName, "Pro")
        let reloadsAfterLogin = await harness.widgetReloads.refreshCount
        XCTAssertEqual(reloadsAfterLogin, 1)

        // 3. 再次打开登录窗口并中途取消：不覆盖既有会话与快照
        let cancelAttemptID = await harness.coordinator.beginLogin()
        await harness.coordinator.cancelLogin(attemptID: cancelAttemptID)
        XCTAssertEqual(
            try harness.sessionStore.loadCookieHeader(),
            "__Secure-1PSID=fake-psid-e2e; __Secure-1PSIDTS=fake-ts-e2e"
        )

        // 4. 退出登录：清除会话、状态与共享快照，并触发小组件刷新
        try await harness.coordinator.signOut()
        let clearedState = await harness.scheduler.currentState()
        XCTAssertEqual(clearedState.providers[.gemini]?.credentialStatus, .missing)
        XCTAssertNil(clearedState.providers[.gemini]?.snapshot)
        let cachedAfterSignOut = try await harness.snapshotStore.load(for: .gemini)
        XCTAssertNil(cachedAfterSignOut)
        let reloadsAfterSignOut = await harness.widgetReloads.refreshCount
        XCTAssertEqual(reloadsAfterSignOut, 2)
    }

    private struct IntegrationHarness {
        let tempDir: URL
        let sessionStore: KeychainGeminiSessionStore
        let snapshotStore: SnapshotStore
        let scheduler: UsageScheduler
        let coordinator: GeminiWebLoginCoordinator
        let widgetReloads: LoginActionCounter
    }

    private func makeHarness() throws -> IntegrationHarness {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-tool-gemini-login-\(UUID().uuidString)", isDirectory: true)
        let now = Date(timeIntervalSince1970: 1_796_560_000)
        let htmlData = try loadFixture("gemini_usage_ssr_valid.html")
        let sessionStore = KeychainGeminiSessionStore(backend: InMemoryLoginKeychainBackend())
        let snapshotStore = SnapshotStore(directoryURL: tempDir)
        let widgetReloads = LoginActionCounter()
        let httpClient = StaticLoginMockHTTPClient { request in
            guard let url = request.url ?? GeminiProvider.usageEndpoint,
                  let response = HTTPURLResponse(
                      url: url,
                      statusCode: 200,
                      httpVersion: "HTTP/1.1",
                      headerFields: ["Content-Type": "text/html; charset=utf-8"]
                  )
            else {
                throw ProviderError.invalidResponse("无法构造 Mock 响应")
            }
            return (htmlData, response)
        }
        let provider = GeminiProvider(sessionStore: sessionStore, httpClient: httpClient, nowProvider: { now })
        let scheduler = UsageScheduler(
            providers: [provider],
            store: snapshotStore,
            nowProvider: { now },
            onReloadWidgets: { await widgetReloads.recordRefresh() }
        )
        let coordinator = GeminiWebLoginCoordinator(
            sessionStore: sessionStore,
            nowProvider: { now },
            onRefreshGemini: { await scheduler.refreshProvider(.gemini) },
            onClearGeminiState: { await scheduler.clearProviderState(for: .gemini) }
        )
        return IntegrationHarness(
            tempDir: tempDir,
            sessionStore: sessionStore,
            snapshotStore: snapshotStore,
            scheduler: scheduler,
            coordinator: coordinator,
            widgetReloads: widgetReloads
        )
    }

    private func loadFixture(_ filename: String) throws -> Data {
        let url = try XCTUnwrap(
            Bundle.module.url(forResource: filename, withExtension: nil, subdirectory: "Fixtures")
        )
        return try Data(contentsOf: url)
    }
}

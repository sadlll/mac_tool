import Foundation
import MacToolCore
import XCTest

final class InMemoryLoginKeychainBackend: GeminiKeychainBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]

    func read(service: String, account: String) throws -> String? {
        lock.withLock { storage["\(service)::\(account)"] }
    }

    func upsert(_ value: String, service: String, account: String) throws {
        lock.withLock { storage["\(service)::\(account)"] = value }
    }

    func delete(service: String, account: String) throws {
        lock.withLock { _ = storage.removeValue(forKey: "\(service)::\(account)") }
    }
}

actor LoginActionCounter {
    private(set) var refreshCount = 0
    private(set) var clearCount = 0

    func recordRefresh() {
        refreshCount += 1
    }

    func recordClear() {
        clearCount += 1
    }
}

struct StaticLoginMockHTTPClient: HTTPClient {
    let handler: @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try handler(request)
    }
}

func makeTestCookie(
    name: String,
    value: String,
    domain: String,
    path: String,
    expiresDate: Date? = nil
) -> HTTPCookie {
    var properties: [HTTPCookiePropertyKey: Any] = [
        .name: name,
        .value: value,
        .domain: domain,
        .path: path,
        .secure: "TRUE",
    ]
    if let expiresDate {
        properties[.expires] = expiresDate
    }
    guard let cookie = HTTPCookie(properties: properties) else {
        fatalError("无法构造测试 HTTPCookie: \(name)")
    }
    return cookie
}

private final class FailingSaveGeminiSessionStore: GeminiSessionStore {
    func detectStatus() -> CredentialStatus {
        .missing
    }

    func loadCookieHeader() throws -> String {
        throw ProviderError.credentialMissing
    }

    func saveCookieHeader(_: String) throws {
        throw ProviderError.credentialInvalid("钥匙串写入失败（模拟）")
    }

    func clearSession() throws {}
}

final class GeminiWebLoginTests: XCTestCase {
    func testCookieFormatFiltersDomainPathExpiryAndPrioritizesGeminiDomain() throws {
        let now = Date(timeIntervalSince1970: 1_796_560_000)
        let cookies = [
            makeTestCookie(name: "PREF", value: "gemini-val", domain: "gemini.google.com", path: "/"),
            makeTestCookie(name: "__Secure-1PSID", value: "fake-psid-001", domain: ".google.com", path: "/"),
            makeTestCookie(name: "PREF", value: "google-val", domain: ".google.com", path: "/"),
            makeTestCookie(name: "__Secure-1PSIDTS", value: "fake-ts-001", domain: "gemini.google.com", path: "/usage"),
            makeTestCookie(name: "ACCOUNT_ONLY", value: "skip-path", domain: ".google.com", path: "/accounts"),
            makeTestCookie(name: "GAPS", value: "skip-host", domain: "accounts.google.com", path: "/"),
            makeTestCookie(name: "YSC", value: "skip-other", domain: ".youtube.com", path: "/"),
            makeTestCookie(
                name: "SID",
                value: "expired-sid",
                domain: ".google.com",
                path: "/",
                expiresDate: now.addingTimeInterval(-60)
            ),
            makeTestCookie(name: "WEIRD", value: "a;b", domain: ".google.com", path: "/"),
        ]

        let formatted = try GeminiCookieParser.format(cookies: cookies, referenceDate: now)
        XCTAssertEqual(
            formatted,
            "__Secure-1PSID=fake-psid-001; PREF=gemini-val; __Secure-1PSIDTS=fake-ts-001"
        )
    }

    func testIsLoggedInUsageURLAcceptsOnlyGeminiUsagePages() {
        let accepted = [
            "https://gemini.google.com/usage",
            "https://gemini.google.com/usage/",
            "https://gemini.google.com/usage?hl=zh-CN",
            "https://gemini.google.com/u/0/usage",
            "https://gemini.google.com/u/2/usage/",
        ]
        for raw in accepted {
            XCTAssertTrue(
                GeminiWebLoginCoordinator.isLoggedInUsageURL(URL(string: raw)),
                "应识别为 Gemini 用量页：\(raw)"
            )
        }

        let rejected = [
            "http://gemini.google.com/usage",
            "https://gemini.google.com/",
            "https://gemini.google.com/app",
            "https://gemini.google.com/u/abc/usage",
            "https://accounts.google.com/ServiceLogin?continue=https://gemini.google.com/usage",
            "https://accounts.google.com/v3/signin/identifier",
            "https://myaccount.google.com/usage",
            "https://evilgemini.google.com/usage",
        ]
        XCTAssertFalse(GeminiWebLoginCoordinator.isLoggedInUsageURL(nil))
        for raw in rejected {
            XCTAssertFalse(
                GeminiWebLoginCoordinator.isLoggedInUsageURL(URL(string: raw)),
                "不应误判为已登录 Gemini 用量页：\(raw)"
            )
        }
    }

    func testLoginWaitsOnSignInAndUnauthenticatedUsagePages() async throws {
        let store = KeychainGeminiSessionStore(backend: InMemoryLoginKeychainBackend())
        let coordinator = GeminiWebLoginCoordinator(sessionStore: store)
        let attemptID = await coordinator.beginLogin()
        let validCookies = [
            makeTestCookie(name: "__Secure-1PSID", value: "fake-psid-login", domain: ".google.com", path: "/"),
        ]
        let nonAuthCookies = [
            makeTestCookie(name: "SOCS", value: "consent-only", domain: ".google.com", path: "/"),
        ]

        let onSignIn = try await coordinator.evaluateNavigation(
            url: URL(string: "https://accounts.google.com/v3/signin/identifier"),
            cookies: validCookies,
            attemptID: attemptID
        )
        let onUnauth = try await coordinator.evaluateNavigation(
            url: URL(string: "https://gemini.google.com/usage"),
            cookies: nonAuthCookies,
            attemptID: attemptID
        )
        XCTAssertEqual(onSignIn, .waitingForLogin)
        XCTAssertEqual(onUnauth, .waitingForLogin)
        XCTAssertEqual(store.detectStatus(), .missing)
    }

    func testLoginCompletesImmediatelyWithoutBlockingRefreshAndIsIdempotent() async throws {
        let now = Date(timeIntervalSince1970: 1_796_560_000)
        let store = KeychainGeminiSessionStore(backend: InMemoryLoginKeychainBackend())
        let counter = LoginActionCounter()
        let coordinator = GeminiWebLoginCoordinator(
            sessionStore: store,
            nowProvider: { now },
            onRefreshGemini: { await counter.recordRefresh() }
        )
        let attemptID = await coordinator.beginLogin()
        let usageURL = URL(string: "https://gemini.google.com/usage")
        let validCookies = [
            makeTestCookie(name: "__Secure-1PSID", value: "fake-psid-login", domain: ".google.com", path: "/"),
            makeTestCookie(name: "__Secure-1PSIDTS", value: "fake-ts-login", domain: "gemini.google.com", path: "/"),
            makeTestCookie(name: "GAPS", value: "skip-accounts", domain: "accounts.google.com", path: "/"),
        ]

        let completed = try await coordinator.evaluateNavigation(
            url: usageURL,
            cookies: validCookies,
            attemptID: attemptID
        )
        XCTAssertEqual(completed, .completed)
        XCTAssertEqual(try store.loadCookieHeader(), "__Secure-1PSID=fake-psid-login; __Secure-1PSIDTS=fake-ts-login")
        let refreshBeforeTeardown = await counter.refreshCount
        XCTAssertEqual(refreshBeforeTeardown, 0)

        await coordinator.refreshAfterLogin()
        let refreshAfterComplete = await counter.refreshCount
        XCTAssertEqual(refreshAfterComplete, 1)
        let duplicate = try await coordinator.evaluateNavigation(
            url: usageURL,
            cookies: validCookies,
            attemptID: attemptID
        )
        XCTAssertEqual(duplicate, .waitingForLogin)
    }

    func testStaleCancelAndStaleEvaluateDoNotInterfereWithReopenedLoginAttempt() async throws {
        let store = KeychainGeminiSessionStore(backend: InMemoryLoginKeychainBackend())
        let coordinator = GeminiWebLoginCoordinator(sessionStore: store)

        let firstAttempt = await coordinator.beginLogin()
        let secondAttempt = await coordinator.beginLogin()
        XCTAssertNotEqual(firstAttempt, secondAttempt)

        // 旧窗口延迟触发 cancelLogin(attemptID: firstAttempt) 不得关闭新打开的登录尝试
        await coordinator.cancelLogin(attemptID: firstAttempt)

        let usageURL = URL(string: "https://gemini.google.com/usage")
        let staleCookies = [
            makeTestCookie(name: "__Secure-1PSID", value: "stale-psid", domain: ".google.com", path: "/"),
        ]
        let staleEval = try await coordinator.evaluateNavigation(
            url: usageURL,
            cookies: staleCookies,
            attemptID: firstAttempt
        )
        XCTAssertEqual(staleEval, .waitingForLogin)
        XCTAssertEqual(store.detectStatus(), .missing)

        let freshCookies = [
            makeTestCookie(name: "__Secure-1PSID", value: "fresh-psid", domain: ".google.com", path: "/"),
        ]
        let freshEval = try await coordinator.evaluateNavigation(
            url: usageURL,
            cookies: freshCookies,
            attemptID: secondAttempt
        )
        XCTAssertEqual(freshEval, .completed)
        XCTAssertEqual(try store.loadCookieHeader(), "__Secure-1PSID=fresh-psid")
    }

    func testCancelLoginPreservesExistingSessionAndIgnoresLateCallbacks() async throws {
        let store = KeychainGeminiSessionStore(backend: InMemoryLoginKeychainBackend())
        try store.saveCookieHeader("__Secure-1PSID=existing-valid-session")
        let counter = LoginActionCounter()
        let coordinator = GeminiWebLoginCoordinator(
            sessionStore: store,
            onRefreshGemini: { await counter.recordRefresh() },
            onClearGeminiState: { await counter.recordClear() }
        )

        let attemptID = await coordinator.beginLogin()
        await coordinator.cancelLogin(attemptID: attemptID)

        XCTAssertEqual(try store.loadCookieHeader(), "__Secure-1PSID=existing-valid-session")
        let refreshCountAfterCancel = await counter.refreshCount
        let clearCountAfterCancel = await counter.clearCount
        XCTAssertEqual(refreshCountAfterCancel, 0)
        XCTAssertEqual(clearCountAfterCancel, 0)

        let lateCookies = [
            makeTestCookie(
                name: "__Secure-1PSID",
                value: "late-cookie-should-not-save",
                domain: ".google.com",
                path: "/"
            ),
        ]
        let lateEvaluation = try await coordinator.evaluateNavigation(
            url: URL(string: "https://gemini.google.com/usage"),
            cookies: lateCookies,
            attemptID: attemptID
        )
        XCTAssertEqual(lateEvaluation, .waitingForLogin)
        XCTAssertEqual(try store.loadCookieHeader(), "__Secure-1PSID=existing-valid-session")
    }

    func testManualImportAndSignOutShareSameSessionStoreAndCallbacks() async throws {
        let store = KeychainGeminiSessionStore(backend: InMemoryLoginKeychainBackend())
        let counter = LoginActionCounter()
        let coordinator = GeminiWebLoginCoordinator(
            sessionStore: store,
            onRefreshGemini: { await counter.recordRefresh() },
            onClearGeminiState: { await counter.recordClear() }
        )

        try await coordinator.importManualCookie("Cookie: __Secure-1PSID=manual-psid; __Secure-1PSIDTS=manual-ts")
        XCTAssertEqual(
            try store.loadCookieHeader(),
            "__Secure-1PSID=manual-psid; __Secure-1PSIDTS=manual-ts"
        )
        let refreshCount = await counter.refreshCount
        XCTAssertEqual(refreshCount, 1)

        let attemptID = await coordinator.beginLogin()
        try await coordinator.signOut()
        XCTAssertEqual(store.detectStatus(), .missing)
        let clearCount = await counter.clearCount
        XCTAssertEqual(clearCount, 1)

        // 退出登录后，先前开启的网页登录也应已取消，不再误写入
        let afterSignOut = try await coordinator.evaluateNavigation(
            url: URL(string: "https://gemini.google.com/usage"),
            cookies: [makeTestCookie(name: "__Secure-1PSID", value: "stale-login", domain: ".google.com", path: "/")],
            attemptID: attemptID
        )
        XCTAssertEqual(afterSignOut, .waitingForLogin)
        XCTAssertEqual(store.detectStatus(), .missing)
    }

    func testLoginPropagatesStorageFailureWithoutTriggeringRefresh() async {
        let counter = LoginActionCounter()
        let coordinator = GeminiWebLoginCoordinator(
            sessionStore: FailingSaveGeminiSessionStore(),
            onRefreshGemini: { await counter.recordRefresh() }
        )

        let attemptID = await coordinator.beginLogin()
        let validCookies = [
            makeTestCookie(name: "__Secure-1PSID", value: "fake-psid-fail", domain: ".google.com", path: "/"),
        ]
        do {
            _ = try await coordinator.evaluateNavigation(
                url: URL(string: "https://gemini.google.com/usage"),
                cookies: validCookies,
                attemptID: attemptID
            )
            XCTFail("期望透传存储写入错误")
        } catch let error as ProviderError {
            XCTAssertEqual(error, .credentialInvalid("钥匙串写入失败（模拟）"))
        } catch {
            XCTFail("非预期错误：\(error)")
        }

        let refreshCount = await counter.refreshCount
        XCTAssertEqual(refreshCount, 0)

        // 存储失败后本次登录应已结束，后续残留回调不再重复触发写入
        let subsequent = try? await coordinator.evaluateNavigation(
            url: URL(string: "https://gemini.google.com/usage"),
            cookies: validCookies,
            attemptID: attemptID
        )
        XCTAssertEqual(subsequent, .waitingForLogin)
    }
}

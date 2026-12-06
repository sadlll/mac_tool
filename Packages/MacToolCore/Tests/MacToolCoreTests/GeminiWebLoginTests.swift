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

    func testLoginSavesFilteredCookiesTriggersImmediateRefreshAndIsIdempotent() async throws {
        let now = Date(timeIntervalSince1970: 1_796_560_000)
        let store = KeychainGeminiSessionStore(backend: InMemoryLoginKeychainBackend())
        let counter = LoginActionCounter()
        let coordinator = GeminiWebLoginCoordinator(
            sessionStore: store,
            nowProvider: { now },
            onRefreshGemini: { await counter.recordRefresh() },
            onClearGeminiState: { await counter.recordClear() }
        )

        await coordinator.beginLogin()

        let signInURL = URL(string: "https://accounts.google.com/v3/signin/identifier")
        let usageURL = URL(string: "https://gemini.google.com/usage")
        let validCookies = [
            makeTestCookie(name: "__Secure-1PSID", value: "fake-psid-login", domain: ".google.com", path: "/"),
            makeTestCookie(name: "__Secure-1PSIDTS", value: "fake-ts-login", domain: "gemini.google.com", path: "/"),
            makeTestCookie(name: "GAPS", value: "skip-accounts", domain: "accounts.google.com", path: "/"),
        ]

        // 在登录页即使已有部分 Cookie，也不应提前完成
        let onSignIn = try await coordinator.evaluateNavigation(url: signInURL, cookies: validCookies)
        XCTAssertEqual(onSignIn, .waitingForLogin)
        XCTAssertEqual(store.detectStatus(), .missing)
        let refreshCountAfterSignIn = await counter.refreshCount
        XCTAssertEqual(refreshCountAfterSignIn, 0)

        // 到达 /usage 但尚未携带认证 Cookie（如重定向前瞬态）应继续等待
        let nonAuthCookies = [
            makeTestCookie(name: "SOCS", value: "consent-only", domain: ".google.com", path: "/"),
        ]
        let onUnauthenticatedUsage = try await coordinator.evaluateNavigation(url: usageURL, cookies: nonAuthCookies)
        XCTAssertEqual(onUnauthenticatedUsage, .waitingForLogin)
        XCTAssertEqual(store.detectStatus(), .missing)

        // 到达已登录 /usage 且携带认证 Cookie -> 保存并立即触发一次刷新
        let completed = try await coordinator.evaluateNavigation(url: usageURL, cookies: validCookies)
        XCTAssertEqual(completed, .completed)
        XCTAssertEqual(
            try store.loadCookieHeader(),
            "__Secure-1PSID=fake-psid-login; __Secure-1PSIDTS=fake-ts-login"
        )
        let refreshCountAfterComplete = await counter.refreshCount
        XCTAssertEqual(refreshCountAfterComplete, 1)

        // 同一登录周期内的重复回调（如 didCommit + didFinish）不应重复保存或重复刷新
        let duplicate = try await coordinator.evaluateNavigation(url: usageURL, cookies: validCookies)
        XCTAssertEqual(duplicate, .waitingForLogin)
        let refreshCountAfterDuplicate = await counter.refreshCount
        XCTAssertEqual(refreshCountAfterDuplicate, 1)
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

        await coordinator.beginLogin()
        await coordinator.cancelLogin()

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
            cookies: lateCookies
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

        await coordinator.beginLogin()
        try await coordinator.signOut()
        XCTAssertEqual(store.detectStatus(), .missing)
        let clearCount = await counter.clearCount
        XCTAssertEqual(clearCount, 1)

        // 退出登录后，先前开启的网页登录也应已取消，不再误写入
        let afterSignOut = try await coordinator.evaluateNavigation(
            url: URL(string: "https://gemini.google.com/usage"),
            cookies: [makeTestCookie(name: "__Secure-1PSID", value: "stale-login", domain: ".google.com", path: "/")]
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

        await coordinator.beginLogin()
        let validCookies = [
            makeTestCookie(name: "__Secure-1PSID", value: "fake-psid-fail", domain: ".google.com", path: "/"),
        ]
        do {
            _ = try await coordinator.evaluateNavigation(
                url: URL(string: "https://gemini.google.com/usage"),
                cookies: validCookies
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
            cookies: validCookies
        )
        XCTAssertEqual(subsequent, .waitingForLogin)
    }
}

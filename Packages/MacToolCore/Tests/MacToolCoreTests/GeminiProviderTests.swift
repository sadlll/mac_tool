import Foundation
import MacToolCore
import XCTest

private final class RecordingMockHTTPClient: HTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private let handler: @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)
    private(set) var recordedRequests: [URLRequest] = []

    init(handler: @escaping @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)) {
        self.handler = handler
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock {
            recordedRequests.append(request)
        }
        return try handler(request)
    }

    var requestCount: Int {
        lock.withLock { recordedRequests.count }
    }
}

private final class InMemoryGeminiKeychainBackend: GeminiKeychainBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]
    private(set) var readCount = 0
    private(set) var upsertCount = 0
    private(set) var deleteCount = 0

    func read(service: String, account: String) throws -> String? {
        lock.withLock {
            readCount += 1
            return storage["\(service)::\(account)"]
        }
    }

    func upsert(_ value: String, service: String, account: String) throws {
        lock.withLock {
            upsertCount += 1
            storage["\(service)::\(account)"] = value
        }
    }

    func delete(service: String, account: String) throws {
        lock.withLock {
            deleteCount += 1
            storage.removeValue(forKey: "\(service)::\(account)")
        }
    }

    func seed(_ value: String, service: String, account: String) {
        lock.withLock {
            storage["\(service)::\(account)"] = value
        }
    }
}

final class GeminiProviderTests: XCTestCase {
    func testCookieParserNormalizesHeaderAndSemicolonFormats() throws {
        let rawHeader = "Cookie: __Secure-1PSID=fake-psid-value==; __Secure-1PSIDTS=fake-ts-123; NID=511=abc"
        let normalized = try GeminiCookieParser.parseAndNormalize(rawHeader)
        XCTAssertEqual(
            normalized,
            "__Secure-1PSID=fake-psid-value==; __Secure-1PSIDTS=fake-ts-123; NID=511=abc"
        )

        let plainPairs = "  SID=fake-sid-001; __Secure-1PSID=old-val; __Secure-1PSID=new-val; Secure; Path=/  "
        let normalizedPlain = try GeminiCookieParser.parseAndNormalize(plainPairs)
        XCTAssertEqual(normalizedPlain, "SID=fake-sid-001; __Secure-1PSID=new-val")
    }

    func testCookieParserSkipsEmptyValuePairsWhileValidatingRemainingAuthCookies() throws {
        let withEmptyPairs = "AEC=; __Secure-1PSID=fake-psid-val; EMPTY_ONLY=  ; __Secure-1PSIDTS=fake-ts-val2"
        let normalized = try GeminiCookieParser.parseAndNormalize(withEmptyPairs)
        XCTAssertEqual(
            normalized,
            "__Secure-1PSID=fake-psid-val; __Secure-1PSIDTS=fake-ts-val2"
        )
    }

    func testCookieParserRejectsEmptyMalformedAndNonGoogleCookies() {
        let invalidInputs = [
            "",
            "   \n\t  ",
            "Cookie:   ",
            "not-a-cookie-pair",
            "foo=bar; baz=qux",
            "__Secure-1PSID=",
            "bad name=; __Secure-1PSID=valid",
            "__Secure-1PSID=abc\r\nX-Injected: 1",
        ]

        for input in invalidInputs {
            XCTAssertThrowsError(try GeminiCookieParser.parseAndNormalize(input), "输入应被拒绝：\(input)") { error in
                if case .credentialInvalid = error as? ProviderError {
                    // expected
                } else {
                    XCTFail("期望抛出 ProviderError.credentialInvalid，实际：\(error)")
                }
            }
        }
    }

    func testKeychainSessionStoreLifecycleAndInMemoryCaching() throws {
        let backend = InMemoryGeminiKeychainBackend()
        let store = KeychainGeminiSessionStore(backend: backend)

        XCTAssertEqual(store.detectStatus(), .missing)
        XCTAssertThrowsError(try store.loadCookieHeader()) { error in
            XCTAssertEqual(error as? ProviderError, .credentialMissing)
        }

        try store.saveCookieHeader("Cookie: __Secure-1PSID=fake-psid-001; __Secure-1PSIDTS=fake-ts-002")
        XCTAssertEqual(store.detectStatus(), .available(source: KeychainGeminiSessionStore.defaultDisplaySource))
        XCTAssertEqual(
            try store.loadCookieHeader(),
            "__Secure-1PSID=fake-psid-001; __Secure-1PSIDTS=fake-ts-002"
        )
        XCTAssertEqual(backend.upsertCount, 1)

        // 命中内存缓存，后续检测和读取不再重复访问底层钥匙串。
        let readsAfterSave = backend.readCount
        XCTAssertEqual(store.detectStatus(), .available(source: KeychainGeminiSessionStore.defaultDisplaySource))
        XCTAssertEqual(
            try store.loadCookieHeader(),
            "__Secure-1PSID=fake-psid-001; __Secure-1PSIDTS=fake-ts-002"
        )
        XCTAssertEqual(backend.readCount, readsAfterSave)

        try store.clearSession()
        XCTAssertEqual(backend.deleteCount, 1)
        XCTAssertEqual(store.detectStatus(), .missing)
        XCTAssertThrowsError(try store.loadCookieHeader()) { error in
            XCTAssertEqual(error as? ProviderError, .credentialMissing)
        }
    }

    func testKeychainSessionStoreDetectsCorruptedStoredCookieAsInvalid() {
        let backend = InMemoryGeminiKeychainBackend()
        backend.seed(
            "foo=bar",
            service: KeychainGeminiSessionStore.defaultService,
            account: KeychainGeminiSessionStore.defaultAccount
        )
        let store = KeychainGeminiSessionStore(backend: backend)

        if case .invalid = store.detectStatus() {
            // expected
        } else {
            XCTFail("期望返回 .invalid 状态")
        }
    }

    func testProviderMissingSessionSkipsNetworkAndThrowsCredentialMissing() async {
        let store = KeychainGeminiSessionStore(backend: InMemoryGeminiKeychainBackend())
        let httpClient = RecordingMockHTTPClient { _ in
            throw ProviderError.invalidResponse("未登录时不应发起任何网络请求")
        }
        let provider = GeminiProvider(sessionStore: store, httpClient: httpClient)

        let status = await provider.detectCredential()
        XCTAssertEqual(status, .missing)

        do {
            _ = try await provider.fetchUsage()
            XCTFail("期望抛出 ProviderError.credentialMissing")
        } catch let error as ProviderError {
            XCTAssertEqual(error, .credentialMissing)
        } catch {
            XCTFail("非预期错误：\(error)")
        }
        XCTAssertEqual(httpClient.requestCount, 0)
    }

    func testProviderFetchUsageSuccessSendsExpectedRequestAndParsesSnapshot() async throws {
        let store = KeychainGeminiSessionStore(backend: InMemoryGeminiKeychainBackend())
        try store.saveCookieHeader("__Secure-1PSID=fake-psid-abc; __Secure-1PSIDTS=fake-ts-xyz")
        let htmlData = try loadFixture("gemini_usage_ssr_valid.html")
        let fetchedAt = Date(timeIntervalSince1970: 1_796_560_000)

        let httpClient = RecordingMockHTTPClient { request in
            let response = try Self.makeMockResponse(
                url: request.url,
                statusCode: 200,
                headers: ["Content-Type": "text/html; charset=utf-8"]
            )
            return (htmlData, response)
        }

        let provider = GeminiProvider(sessionStore: store, httpClient: httpClient, nowProvider: { fetchedAt })

        let status = await provider.detectCredential()
        XCTAssertEqual(status, .available(source: KeychainGeminiSessionStore.defaultDisplaySource))

        let snapshot = try await provider.fetchUsage()
        XCTAssertEqual(snapshot.provider, .gemini)
        XCTAssertEqual(snapshot.planName, "Pro")
        XCTAssertEqual(snapshot.primaryWindow?.id, "session_5h")
        XCTAssertEqual(snapshot.secondaryWindow?.id, "weekly")

        let sentRequest = try XCTUnwrap(httpClient.recordedRequests.first)
        XCTAssertEqual(sentRequest.url?.absoluteString, "https://gemini.google.com/usage")
        XCTAssertEqual(sentRequest.httpMethod, "GET")
        XCTAssertEqual(
            sentRequest.value(forHTTPHeaderField: "Cookie"),
            "__Secure-1PSID=fake-psid-abc; __Secure-1PSIDTS=fake-ts-xyz"
        )
        XCTAssertTrue(sentRequest.value(forHTTPHeaderField: "Accept")?.contains("text/html") == true)
        XCTAssertFalse(sentRequest.value(forHTTPHeaderField: "User-Agent")?.isEmpty ?? true)
    }

    func testProviderMaps401403AndLoginRedirectsToUnauthorized() async throws {
        let store = KeychainGeminiSessionStore(backend: InMemoryGeminiKeychainBackend())
        try store.saveCookieHeader("__Secure-1PSID=fake-psid-expired")

        for statusCode in [401, 403] {
            let client = RecordingMockHTTPClient { request in
                try (Data(), Self.makeMockResponse(url: request.url, statusCode: statusCode))
            }
            await assertFetchThrowsUnauthorized(GeminiProvider(sessionStore: store, httpClient: client))
        }

        let redirectClient = RecordingMockHTTPClient { request in
            let response = try Self.makeMockResponse(
                url: request.url,
                statusCode: 302,
                headers: [
                    "Location": "https://accounts.google.com/ServiceLogin?continue=https://gemini.google.com/usage",
                ]
            )
            return (Data(), response)
        }
        await assertFetchThrowsUnauthorized(GeminiProvider(sessionStore: store, httpClient: redirectClient))

        let signInURL = try XCTUnwrap(URL(string: "https://accounts.google.com/v3/signin/identifier"))
        let followedClient = RecordingMockHTTPClient { _ in
            try (Data("<html></html>".utf8), Self.makeMockResponse(url: signInURL, statusCode: 200))
        }
        await assertFetchThrowsUnauthorized(GeminiProvider(sessionStore: store, httpClient: followedClient))
    }

    func testProviderMapsTransportErrorToNetworkFailure() async throws {
        let store = KeychainGeminiSessionStore(backend: InMemoryGeminiKeychainBackend())
        try store.saveCookieHeader("__Secure-1PSID=fake-psid-timeout")
        let timeoutClient = RecordingMockHTTPClient { _ in
            throw URLError(.timedOut)
        }
        let provider = GeminiProvider(sessionStore: store, httpClient: timeoutClient)

        do {
            _ = try await provider.fetchUsage()
            XCTFail("超时期望抛出 .networkFailure")
        } catch let error as ProviderError {
            if case .networkFailure = error {
                // expected
            } else {
                XCTFail("期望 .networkFailure，实际：\(error)")
            }
        }
    }

    private func assertFetchThrowsUnauthorized(_ provider: GeminiProvider) async {
        do {
            _ = try await provider.fetchUsage()
            XCTFail("期望抛出 ProviderError.unauthorized")
        } catch let error as ProviderError {
            XCTAssertEqual(error, .unauthorized)
        } catch {
            XCTFail("非预期错误：\(error)")
        }
    }

    private static func makeMockResponse(
        url: URL?,
        statusCode: Int,
        headers: [String: String]? = nil
    ) throws -> HTTPURLResponse {
        guard let targetURL = url ?? GeminiProvider.usageEndpoint,
              let response = HTTPURLResponse(
                  url: targetURL,
                  statusCode: statusCode,
                  httpVersion: "HTTP/1.1",
                  headerFields: headers
              )
        else {
            throw ProviderError.invalidResponse("无法构造 Mock HTTP 响应")
        }
        return response
    }

    private func loadFixture(_ filename: String) throws -> Data {
        let url = try XCTUnwrap(
            Bundle.module.url(forResource: filename, withExtension: nil, subdirectory: "Fixtures")
        )
        return try Data(contentsOf: url)
    }
}

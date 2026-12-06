import Foundation

/// Gemini 用量提供方。
///
/// 接口来源：Google Gemini 非官方网页用量页 `https://gemini.google.com/usage`（可能变化）。
/// 后台轮询严格使用 ephemeral `URLSession` 且禁止跨域名静默重定向，域名白名单仅限 `gemini.google.com`。
public struct GeminiProvider: UsageProvider {
    /// Gemini 用量页地址（仅发往官方域名 `gemini.google.com`）。
    public static let usageEndpoint = URL(string: "https://gemini.google.com/usage")

    private static let browserUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
            + "(KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    public let id: ProviderID = .gemini

    private let sessionStore: any GeminiSessionStore
    private let httpClient: any HTTPClient
    private let parser: GeminiUsageParser
    private let nowProvider: @Sendable () -> Date

    /// 初始化 Gemini Provider。
    public init(
        sessionStore: any GeminiSessionStore = KeychainGeminiSessionStore(),
        httpClient: any HTTPClient = EphemeralHTTPClient(allowsCrossHostRedirects: false),
        parser: GeminiUsageParser = GeminiUsageParser(),
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.sessionStore = sessionStore
        self.httpClient = httpClient
        self.parser = parser
        self.nowProvider = nowProvider
    }

    public func detectCredential() async -> CredentialStatus {
        sessionStore.detectStatus()
    }

    public func fetchUsage() async throws -> UsageSnapshot {
        let cookieHeader = try sessionStore.loadCookieHeader()
        guard let endpoint = Self.usageEndpoint else {
            throw ProviderError.invalidResponse("Gemini 接口地址配置无效")
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        request.setValue(
            "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            forHTTPHeaderField: "Accept"
        )
        request.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        request.setValue(Self.browserUserAgent, forHTTPHeaderField: "User-Agent")

        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await httpClient.data(for: request)
        } catch let error as ProviderError {
            throw error
        } catch {
            throw ProviderError.networkFailure(error.localizedDescription)
        }

        switch response.statusCode {
        case 200 ... 299:
            if isSignInURL(response.url) {
                throw ProviderError.unauthorized
            }
            return try parser.parse(data: data, fetchedAt: nowProvider())
        case 300 ... 399:
            let location = response.value(forHTTPHeaderField: "Location")
            if isSignInLocation(location) {
                throw ProviderError.unauthorized
            }
            throw ProviderError.invalidResponse("HTTP \(response.statusCode)")
        case 401, 403:
            throw ProviderError.unauthorized
        default:
            throw ProviderError.invalidResponse("HTTP \(response.statusCode)")
        }
    }

    private func isSignInURL(_ url: URL?) -> Bool {
        guard let url else {
            return false
        }
        let host = url.host?.lowercased() ?? ""
        if host == "accounts.google.com" || host.hasSuffix(".accounts.google.com") {
            return true
        }
        let path = url.path.lowercased()
        return path.contains("servicelogin") || path.contains("interactivelogin")
    }

    private func isSignInLocation(_ rawLocation: String?) -> Bool {
        guard let location = rawLocation?.trimmingCharacters(in: .whitespacesAndNewlines),
              !location.isEmpty
        else {
            return false
        }
        if let url = URL(string: location), isSignInURL(url) {
            return true
        }
        let lowercased = location.lowercased()
        return lowercased.contains("accounts.google.com")
            || lowercased.contains("servicelogin")
            || lowercased.contains("interactivelogin")
    }
}

import Foundation

/// Gemini 网页会话共用默认配置（后台轮询与按需网页登录的单一事实来源）。
public enum GeminiWebSessionDefaults: Sendable {
    /// Gemini 用量页地址（后台轮询域名白名单仅限 `gemini.google.com`）。
    public static let usageURL = URL(string: "https://gemini.google.com/usage")

    /// 标准 macOS Safari 桌面端 User-Agent，保持后台轮询与按需登录窗口一致。
    public static let browserUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
            + "(KHTML, like Gecko) Version/17.6 Safari/605.1.15"
}

/// Gemini 网页登录流程的导航与会话判定结果。
public enum GeminiWebLoginEvaluation: Equatable, Sendable {
    /// 尚未到达已登录的 Gemini 用量页，或尚未收集到必需的 Google 认证 Cookie，继续等待登录。
    case waitingForLogin
    /// 已成功保存会话并结束当前登录尝试，调用方应立即关闭并销毁登录窗口后再触发异步刷新。
    case completed
}

/// Gemini 网页登录流程的最终结果（供界面展示状态反馈）。
public enum GeminiWebLoginOutcome: Equatable, Sendable {
    /// 登录完成并已保存会话。
    case completed
    /// 用户取消或关闭窗口（不会覆盖或清除既有有效会话）。
    case cancelled
    /// 登录或会话保存失败。
    case failed(String)
}

/// Gemini 按需网页登录与会话流转协调器（纯逻辑层，不依赖 WebKit 或 AppKit）。
///
/// 负责统一收敛：
/// 1. 严格校验按需登录窗口的导航与弹窗白名单域名；
/// 2. 识别是否已到达已登录的 `https://gemini.google.com/usage`；
/// 3. 过滤提取 `HTTPCookie` 并写入 `GeminiSessionStore` 后立即返回 `.completed`，让窗口在网络刷新前销毁；
/// 4. 通过唯一 `attemptID` 隔离每次登录尝试，防止旧窗口延迟取消误伤新打开的登录流程；
/// 5. 复用同一套会话写入与退出清理流程供手动导入 Cookie 与退出登录调用。
public actor GeminiWebLoginCoordinator {
    /// 网页登录入口地址。
    ///
    /// 直接进入 Google `ServiceLogin` 并在登录完成后跳回 `https://gemini.google.com/usage`；
    /// 避免未登录时直访 `/usage` 流式下载近 1 MB 未登录壳页却不自动跳转登录页导致的长时间白屏。
    public static let loginURL = URL(
        string: "https://accounts.google.com/ServiceLogin?continue=https%3A%2F%2Fgemini.google.com%2Fusage"
    )

    /// 标准 macOS Safari 桌面端 User-Agent。
    public static let browserUserAgent = GeminiWebSessionDefaults.browserUserAgent

    private static let allowedMainFrameExactHosts: Set<String> = [
        "gemini.google.com",
        "accounts.google.com",
        "accounts.youtube.com",
        "gds.google.com",
        "consent.google.com",
        "myaccount.google.com",
        "ogs.google.com",
    ]

    private static let allowedSubframeBaseDomains: [String] = [
        "google.com",
        "gstatic.com",
        "googleusercontent.com",
        "googleapis.com",
        "youtube.com",
    ]

    private let sessionStore: any GeminiSessionStore
    private let nowProvider: @Sendable () -> Date
    private let onRefreshGemini: @Sendable () async -> Void
    private let onClearGeminiState: @Sendable () async -> Void
    private var activeAttemptID: UUID?

    /// 初始化 Gemini 网页登录协调器。
    public init(
        sessionStore: any GeminiSessionStore,
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        onRefreshGemini: @escaping @Sendable () async -> Void = {},
        onClearGeminiState: @escaping @Sendable () async -> Void = {}
    ) {
        self.sessionStore = sessionStore
        self.nowProvider = nowProvider
        self.onRefreshGemini = onRefreshGemini
        self.onClearGeminiState = onClearGeminiState
    }

    /// 标记一次新的交互式网页登录开始，并返回本次尝试的唯一令牌。
    @discardableResult
    public func beginLogin() -> UUID {
        let attemptID = UUID()
        activeAttemptID = attemptID
        return attemptID
    }

    /// 评估当前登录窗口导航到的 URL 与 Cookie 集合；仅当 `attemptID` 匹配当前活跃尝试时保存会话并立即返回 `.completed`。
    ///
    /// 本方法不等待网络刷新，以确保调用方在关闭并销毁 `WKWebView` 后再通过 `refreshAfterLogin()` 同步额度。
    public func evaluateNavigation(
        url: URL?,
        cookies: [HTTPCookie],
        attemptID: UUID
    ) throws -> GeminiWebLoginEvaluation {
        guard activeAttemptID == attemptID, Self.isLoggedInUsageURL(url) else {
            return .waitingForLogin
        }

        let cookieHeader: String
        do {
            cookieHeader = try GeminiCookieParser.format(cookies: cookies, referenceDate: nowProvider())
        } catch ProviderError.credentialInvalid {
            return .waitingForLogin
        }

        do {
            try sessionStore.saveCookieHeader(cookieHeader)
        } catch {
            activeAttemptID = nil
            throw error
        }
        activeAttemptID = nil
        return .completed
    }

    /// 在登录窗口完成销毁后触发一次 Gemini 异步刷新。
    public func refreshAfterLogin() async {
        await onRefreshGemini()
    }

    /// 取消指定令牌对应的网页登录（旧窗口的延迟取消不会影响新开启的登录尝试），且不修改已有有效会话。
    public func cancelLogin(attemptID: UUID) {
        guard activeAttemptID == attemptID else {
            return
        }
        activeAttemptID = nil
    }

    /// 手动导入 Cookie 字符串（与网页登录共用同一套会话写入与刷新链路）。
    public func importManualCookie(_ rawInput: String) async throws {
        try sessionStore.saveCookieHeader(rawInput)
        activeAttemptID = nil
        await onRefreshGemini()
    }

    /// 退出 Gemini 登录：终止进行中的网页登录、清除自管会话并触发调度器清理。
    public func signOut() async throws {
        activeAttemptID = nil
        try sessionStore.clearSession()
        await onClearGeminiState()
    }

    /// 判断导航错误是否属于重定向或白名单拦截导致的良性取消（无需向用户展示加载失败横幅）。
    public static func shouldIgnoreNavigationError(_ error: any Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled {
            return true
        }
        // WebKitErrorFrameLoadInterruptedByPolicyChange (102)
        if nsError.domain == "WebKitErrorDomain", nsError.code == 102 {
            return true
        }
        return false
    }

    /// 判断按需登录窗口中的导航或弹窗 URL 是否在允许的 Google / Gemini 认证白名单内。
    public static func isAllowedInteractiveNavigationURL(_ url: URL?, isMainFrame: Bool = true) -> Bool {
        guard let url else {
            return false
        }

        if url.absoluteString.lowercased() == "about:blank" {
            return true
        }

        guard url.scheme?.lowercased() == "https",
              let rawHost = url.host?.lowercased(),
              !rawHost.isEmpty
        else {
            return false
        }

        if isMainFrame {
            if isAllowedMainFrameHost(rawHost) {
                return true
            }
            if rawHost == "www.google.com" {
                return isAllowedGoogleAuthHandoffPath(url.path)
            }
            return false
        }

        if isRegionalGoogleAccountsHost(rawHost) {
            return true
        }
        return allowedSubframeBaseDomains.contains { matchesDomain(host: rawHost, baseDomain: $0) }
    }

    /// 判断主框架或弹窗目标主机名是否属于受信任的 Google / Gemini 交互式认证域名。
    public static func isAllowedMainFrameHost(_ rawHost: String) -> Bool {
        let host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !host.isEmpty else {
            return false
        }
        return allowedMainFrameExactHosts.contains(host) || isRegionalGoogleAccountsHost(host)
    }

    /// 判断当前导航 URL 是否已到达 `gemini.google.com` 的用量页（排除登录页与非 HTTPS）。
    public static func isLoggedInUsageURL(_ url: URL?) -> Bool {
        guard let url,
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "gemini.google.com"
        else {
            return false
        }

        let normalizedPath = url.path.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if normalizedPath == "usage" {
            return true
        }

        let segments = normalizedPath.split(separator: "/")
        guard segments.count == 3,
              segments[0] == "u",
              segments[2] == "usage"
        else {
            return false
        }
        let accountSegment = segments[1]
        return !accountSegment.isEmpty && accountSegment.allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func isRegionalGoogleAccountsHost(_ host: String) -> Bool {
        let prefix = "accounts.google."
        guard host.hasPrefix(prefix) else {
            return false
        }
        let suffix = host.dropFirst(prefix.count)
        let labels = suffix.split(separator: ".", omittingEmptySubsequences: false)
        switch labels.count {
        case 1:
            let tld = labels[0]
            return tld.count == 2 && tld.allSatisfy { $0.isASCII && $0.isLetter }
        case 2:
            let secondLevel = labels[0]
            let ccTLD = labels[1]
            return (secondLevel == "co" || secondLevel == "com")
                && ccTLD.count == 2
                && ccTLD.allSatisfy { $0.isASCII && $0.isLetter }
        default:
            return false
        }
    }

    private static func isAllowedGoogleAuthHandoffPath(_ rawPath: String) -> Bool {
        let path = rawPath.lowercased()
        return path == "/accounts"
            || path.hasPrefix("/accounts/")
            || path == "/checkcookie"
            || path.hasPrefix("/signin")
    }

    private static func matchesDomain(host: String, baseDomain: String) -> Bool {
        host == baseDomain || host.hasSuffix(".\(baseDomain)")
    }
}

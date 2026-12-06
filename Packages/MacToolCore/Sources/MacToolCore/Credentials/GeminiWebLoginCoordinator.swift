import Foundation

/// Gemini 网页登录流程的导航与会话判定结果。
public enum GeminiWebLoginEvaluation: Equatable, Sendable {
    /// 尚未到达已登录的 Gemini 用量页，或尚未收集到必需的 Google 认证 Cookie，继续等待登录。
    case waitingForLogin
    /// 已成功保存会话并触发刷新，应立即关闭并销毁登录窗口。
    case completed
}

/// Gemini 网页登录流程的最终结果（供界面展示状态反馈）。
public enum GeminiWebLoginOutcome: Equatable, Sendable {
    /// 登录完成并已保存会话、触发刷新。
    case completed
    /// 用户取消或关闭窗口（不会覆盖或清除既有有效会话）。
    case cancelled
    /// 登录或会话保存失败。
    case failed(String)
}

/// 菜单栏中 Gemini 行的会话状态分类（与界面展示解耦，便于单元测试）。
public enum GeminiMenuBarState: Equatable, Sendable {
    /// 尚未登录 Gemini。
    case unauthenticated
    /// 登录会话已过期（服务端返回 401/403 或重定向至登录页）。
    case expired
    /// 本地会话格式无效。
    case invalidSession
    /// 已登录但最近一次拉取出现非认证类错误（如网络异常）。
    case error(String)
    /// 正常或尚未完成首次检测。
    case healthy
}

/// 基于 `ProviderRuntimeState` 推导的 Gemini 菜单栏与设置页交互状态。
public struct GeminiSessionPresentation: Equatable, Sendable {
    /// 菜单栏行展示状态。
    public let menuBarState: GeminiMenuBarState
    /// 是否应在菜单栏展示「前往设置登录」引导入口。
    public let showsLoginGuidance: Bool
    /// 设置页是否应显示「退出登录」按钮。
    public let canSignOut: Bool

    /// 根据调度器中的 Gemini 运行时状态推导界面展示模型。
    public init(runtimeState: ProviderRuntimeState?) {
        guard let runtimeState else {
            menuBarState = .healthy
            showsLoginGuidance = false
            canSignOut = false
            return
        }

        switch runtimeState.credentialStatus {
        case .missing:
            menuBarState = .unauthenticated
            showsLoginGuidance = true
            canSignOut = false
        case .invalid:
            menuBarState = .invalidSession
            showsLoginGuidance = true
            canSignOut = true
        case .available:
            canSignOut = true
            if runtimeState.lastError == .unauthorized {
                menuBarState = .expired
                showsLoginGuidance = true
            } else if let message = runtimeState.lastErrorMessage {
                menuBarState = .error(message)
                showsLoginGuidance = false
            } else {
                menuBarState = .healthy
                showsLoginGuidance = false
            }
        }
    }
}

/// Gemini 按需网页登录与会话流转协调器（纯逻辑层，不依赖 WebKit 或 AppKit）。
///
/// 负责统一收敛：
/// 1. 识别是否已到达已登录的 `https://gemini.google.com/usage`；
/// 2. 过滤提取 `HTTPCookie` 并写入 `GeminiSessionStore` 后立即触发 Gemini 刷新；
/// 3. 处理取消操作而不覆盖既有有效会话；
/// 4. 复用同一套会话写入与退出清理流程供手动导入 Cookie 与退出登录调用。
public actor GeminiWebLoginCoordinator {
    /// 网页登录入口地址（直接进入用量页，未登录时由 Google 自动跳转至 `accounts.google.com`）。
    public static let loginURL = URL(string: "https://gemini.google.com/usage")

    /// 标准 macOS Safari 桌面端 User-Agent，提升 Google 网页登录兼容性。
    public static let browserUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
            + "(KHTML, like Gecko) Version/17.6 Safari/605.1.15"

    private let sessionStore: any GeminiSessionStore
    private let nowProvider: @Sendable () -> Date
    private let onRefreshGemini: @Sendable () async -> Void
    private let onClearGeminiState: @Sendable () async -> Void
    private var isLoginActive = false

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

    /// 标记一次新的交互式网页登录开始。
    public func beginLogin() {
        isLoginActive = true
    }

    /// 评估当前登录窗口导航到的 URL 与 Cookie 集合；若已登录并成功保存会话则立即触发刷新。
    public func evaluateNavigation(url: URL?, cookies: [HTTPCookie]) async throws -> GeminiWebLoginEvaluation {
        guard isLoginActive, Self.isLoggedInUsageURL(url) else {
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
            isLoginActive = false
            throw error
        }
        isLoginActive = false
        await onRefreshGemini()
        return .completed
    }

    /// 取消当前进行中的网页登录，且不修改或覆盖已有的有效会话。
    public func cancelLogin() {
        isLoginActive = false
    }

    /// 手动导入 Cookie 字符串（与网页登录共用同一套会话写入与刷新链路）。
    public func importManualCookie(_ rawInput: String) async throws {
        try sessionStore.saveCookieHeader(rawInput)
        isLoginActive = false
        await onRefreshGemini()
    }

    /// 退出 Gemini 登录：终止进行中的网页登录、清除自管会话并触发调度器清理。
    public func signOut() async throws {
        isLoginActive = false
        try sessionStore.clearSession()
        await onClearGeminiState()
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
}

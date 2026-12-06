import Foundation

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

/// 设置页「账户关联」列表中 Gemini 行的状态分类。
public enum GeminiSettingsStatus: Equatable, Sendable {
    /// 尚未完成首次凭据检测。
    case undetected
    /// 尚未登录 Gemini。
    case unauthenticated
    /// 已登录且当前会话可用。
    case signedIn(source: String)
    /// 登录会话已过期，需重新登录。
    case expired
    /// 本地会话格式无效。
    case invalid(reason: String)
}

/// 基于 `ProviderRuntimeState` 推导的 Gemini 菜单栏与设置页交互状态。
public struct GeminiSessionPresentation: Equatable, Sendable {
    /// 菜单栏行展示状态。
    public let menuBarState: GeminiMenuBarState
    /// 设置页账户列表展示状态。
    public let settingsStatus: GeminiSettingsStatus
    /// 是否应在菜单栏展示「前往设置登录」引导入口。
    public let showsLoginGuidance: Bool
    /// 设置页是否应显示「退出登录」按钮。
    public let canSignOut: Bool

    /// 根据调度器中的 Gemini 运行时状态推导界面展示模型。
    public init(runtimeState: ProviderRuntimeState?) {
        guard let runtimeState else {
            menuBarState = .healthy
            settingsStatus = .undetected
            showsLoginGuidance = false
            canSignOut = false
            return
        }

        switch runtimeState.credentialStatus {
        case .missing:
            menuBarState = .unauthenticated
            settingsStatus = .unauthenticated
            showsLoginGuidance = true
            canSignOut = false
        case let .invalid(reason):
            menuBarState = .invalidSession
            settingsStatus = .invalid(reason: reason)
            showsLoginGuidance = true
            canSignOut = true
        case let .available(source):
            canSignOut = true
            if runtimeState.lastError == .unauthorized {
                menuBarState = .expired
                settingsStatus = .expired
                showsLoginGuidance = true
            } else if let message = runtimeState.lastErrorMessage {
                menuBarState = .error(message)
                settingsStatus = .signedIn(source: source)
                showsLoginGuidance = false
            } else {
                menuBarState = .healthy
                settingsStatus = .signedIn(source: source)
                showsLoginGuidance = false
            }
        }
    }
}

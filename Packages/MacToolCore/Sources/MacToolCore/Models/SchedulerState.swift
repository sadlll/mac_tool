import Foundation

/// 单个 Provider 的运行时状态，供主应用界面展示。
public struct ProviderRuntimeState: Equatable, Sendable {
    /// 服务标识。
    public let provider: ProviderID
    /// 本地凭据检测状态。
    public var credentialStatus: CredentialStatus
    /// 最新成功的用量快照。
    public var snapshot: UsageSnapshot?
    /// 最近一次拉取失败的结构化错误类型。
    public var lastError: ProviderError?
    /// 最近一次拉取失败的错误描述。
    public var lastErrorMessage: String?
    /// 连续失败次数（用于指数退避）。
    public var consecutiveFailures: Int
    /// 下次允许自动重试的时间；`nil` 表示按正常轮询间隔执行。
    public var nextRetryAt: Date?

    /// 创建单个 Provider 的运行时状态。
    public init(
        provider: ProviderID,
        credentialStatus: CredentialStatus = .missing,
        snapshot: UsageSnapshot? = nil,
        lastError: ProviderError? = nil,
        lastErrorMessage: String? = nil,
        consecutiveFailures: Int = 0,
        nextRetryAt: Date? = nil
    ) {
        self.provider = provider
        self.credentialStatus = credentialStatus
        self.snapshot = snapshot
        self.lastError = lastError
        self.lastErrorMessage = lastErrorMessage
        self.consecutiveFailures = consecutiveFailures
        self.nextRetryAt = nextRetryAt
    }
}

/// 调度器对外发布的整体状态快照。
public struct SchedulerState: Equatable, Sendable {
    /// 各服务状态字典（按服务隔离）。
    public var providers: [ProviderID: ProviderRuntimeState]
    /// 间隔轮询是否暂停。仅熄屏或锁屏时仍可执行每日定时刷新。
    public var isPaused: Bool
    /// 是否正在执行刷新。
    public var isRefreshing: Bool
    /// 最近一次成功刷新时间。
    public var lastUpdatedAt: Date?

    /// 创建调度器状态快照。
    public init(
        providers: [ProviderID: ProviderRuntimeState] = [:],
        isPaused: Bool = false,
        isRefreshing: Bool = false,
        lastUpdatedAt: Date? = nil
    ) {
        self.providers = providers
        self.isPaused = isPaused
        self.isRefreshing = isRefreshing
        self.lastUpdatedAt = lastUpdatedAt
    }
}

extension SchedulerState {
    static func initial() -> Self {
        Self(providers: ProviderID.allCases.reduce(into: [:]) {
            $0[$1] = ProviderRuntimeState(provider: $1)
        })
    }

    mutating func restore(_ cached: [ProviderID: UsageSnapshot]) {
        for (id, snapshot) in cached {
            providers[id, default: ProviderRuntimeState(provider: id)].snapshot = snapshot
        }
        lastUpdatedAt = cached.values.map(\.fetchedAt).max()
    }
}

import Foundation

/// 统一的用量刷新调度器。
/// 负责间隔轮询、每日定时、睡眠/锁屏暂停与唤醒刷新、按 Provider 独立指数退避、写入共享缓存与触发阈值提醒。
public actor UsageScheduler {
    private struct ActiveRefresh {
        let task: Task<Void, Never>
        let coversAllProviders: Bool
    }

    private let providers: [ProviderID: any UsageProvider]
    private let store: SnapshotStore?
    private let backoffPolicy: RetryBackoffPolicy
    private let thresholdEvaluator: ThresholdEvaluator
    private let nowProvider: @Sendable () -> Date
    private let dailyRefreshSleep: @Sendable (Duration) async throws -> Void
    private let morningRequest: @Sendable () async -> Bool
    private let onStateChange: @Sendable (SchedulerState) async -> Void
    private let onAlert: @Sendable (QuotaAlertEvent) async -> Void
    private let onReloadWidgets: @Sendable () async -> Void

    private var polling = AdaptivePolling()
    private var alertSettings: AlertThresholdSettings
    private var state = SchedulerState.initial()
    private var triggeredAlertLevels: [ProviderID: AlertLevel] = [:]
    private var providerGenerations: [ProviderID: UInt64] = [:]
    private var pollingTask: Task<Void, Never>?
    private var dailyRefreshTask: Task<Void, Never>?
    private var dailyRefreshSchedule = DailyRefreshSchedule()
    private var activeRefresh: ActiveRefresh?
    private var immediateRefreshPending = false

    /// 初始化统一调度器。
    public init(
        providers: [any UsageProvider],
        store: SnapshotStore?,
        alertSettings: AlertThresholdSettings = AlertThresholdSettings(),
        backoffPolicy: RetryBackoffPolicy = RetryBackoffPolicy(),
        thresholdEvaluator: ThresholdEvaluator = ThresholdEvaluator(),
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        dailyRefreshSleep: (@Sendable (Duration) async throws -> Void)? = nil,
        morningRequest: @escaping @Sendable () async -> Bool = { false },
        onStateChange: @escaping @Sendable (SchedulerState) async -> Void = { _ in },
        onAlert: @escaping @Sendable (QuotaAlertEvent) async -> Void = { _ in },
        onReloadWidgets: @escaping @Sendable () async -> Void = {}
    ) {
        self.providers = providers.reduce(into: [:]) { $0[$1.id] = $1 }
        self.store = store
        self.alertSettings = alertSettings
        self.backoffPolicy = backoffPolicy
        self.thresholdEvaluator = thresholdEvaluator
        self.nowProvider = nowProvider
        self.dailyRefreshSleep = dailyRefreshSleep ?? { try await DailyRefreshSchedule.sleep(for: $0) }
        self.morningRequest = morningRequest
        self.onStateChange = onStateChange
        self.onAlert = onAlert
        self.onReloadWidgets = onReloadWidgets
    }

    /// 返回当前调度器状态。
    public func currentState() -> SchedulerState {
        state
    }

    /// 启动调度器：先加载本地缓存，再安排间隔轮询和每日定时刷新。
    public func start() async {
        if let store {
            let cached = await store.loadAll()
            state.restore(cached)
        }
        await publishState()
        if !state.isPaused {
            restartPollingLoop(immediateRefresh: true)
            restartDailyRefreshLoop()
        }
    }

    /// 停止调度器并取消后台刷新任务。
    public func stop() {
        pollingTask?.cancel()
        pollingTask = nil
        dailyRefreshTask?.cancel()
        dailyRefreshTask = nil
        activeRefresh?.task.cancel()
        immediateRefreshPending = false
    }

    /// 熄屏或锁屏时仅暂停间隔轮询，让当前请求完成。系统唤醒后仍未亮屏时恢复每日定时。
    public func pausePollingOnly() async {
        state.isPaused = true
        pollingTask?.cancel()
        pollingTask = nil
        immediateRefreshPending = false
        ensureDailyRefreshLoop()
        await publishState()
    }

    /// 系统睡眠时取消所有刷新任务。
    public func pause() async {
        state.isPaused = true
        stop()
        await publishState()
    }

    /// 从暂停状态恢复并立即刷新一次（用于系统唤醒或解锁）。
    public func resumeAndRefresh() async {
        state.isPaused = false
        restartPollingLoop(immediateRefresh: true)
        ensureDailyRefreshLoop()
        await publishState()
    }

    /// 在系统时间或时区变化后，按本地时间重新安排下一次每日定时刷新。
    public func systemClockDidChange() {
        guard dailyRefreshTask != nil else {
            return
        }
        restartDailyRefreshLoop()
    }

    /// 更新阈值提醒配置。
    public func updateAlertSettings(_ settings: AlertThresholdSettings) {
        alertSettings = settings
        if !settings.isEnabled {
            triggeredAlertLevels.removeAll()
        }
    }

    /// 仅重新检测所有服务的本地凭据状态，不发起网络请求。
    public func detectAllCredentials() async {
        for id in ProviderID.allCases {
            let generation = providerGenerations[id, default: 0]
            let status: CredentialStatus = if let provider = providers[id] {
                await provider.detectCredential()
            } else {
                .missing
            }
            guard providerGenerations[id, default: 0] == generation else {
                continue
            }
            var runtime = state.providers[id] ?? ProviderRuntimeState(provider: id)
            runtime.credentialStatus = status
            state.providers[id] = runtime
        }
        await publishState()
    }

    /// 立即手动刷新所有已注册的 Provider（忽略退避冷却时间）。
    public func refreshNow() async {
        await waitForPartialRefresh()
        await performRefresh(respectBackoff: false)
        reschedulePolling()
    }

    /// 立即刷新指定 Provider（忽略退避冷却时间，适用于重新登录后立即同步）。
    public func refreshProvider(_ id: ProviderID) async {
        while let activeRefresh {
            await activeRefresh.task.value
            if state.isPaused || Task.isCancelled {
                return
            }
        }
        await performRefresh(respectBackoff: false, selection: [id])
        reschedulePolling()
    }

    /// 清除指定 Provider 的运行时状态、告警等级与共享缓存快照（例如退出登录时调用）。
    public func clearProviderState(for id: ProviderID) async {
        providerGenerations[id, default: 0] &+= 1
        polling.clear(id, at: nowProvider())
        triggeredAlertLevels.removeValue(forKey: id)
        state.providers[id] = ProviderRuntimeState(provider: id, credentialStatus: .missing)
        state.lastUpdatedAt = state.providers.values.compactMap(\.snapshot?.fetchedAt).max()
        if let store {
            try? await store.remove(for: id)
        }
        await publishState()
        await onReloadWidgets()
    }

    func performDueRefresh() async {
        let due = polling.dueProviders(at: nowProvider())
        guard !due.isEmpty else { return }
        await performRefresh(respectBackoff: true, selection: due)
    }

    /// 执行一次定时刷新（遵守各 Provider 的指数退避冷却时间）。
    public func performScheduledRefresh() async {
        await performRefresh(respectBackoff: true)
    }
}

private extension UsageScheduler {
    func restartPollingLoop(immediateRefresh: Bool) {
        pollingTask?.cancel()
        immediateRefreshPending = immediateRefreshPending || immediateRefresh
        pollingTask = Task { [weak self] in
            guard let self else {
                return
            }
            await performPendingImmediateRefresh()
            while !Task.isCancelled {
                let interval = await nextPollingDelay()
                do {
                    try await Task.sleep(for: .seconds(interval))
                } catch {
                    break
                }
                await performDueRefresh()
            }
        }
    }

    func nextPollingDelay() async -> TimeInterval {
        while let activeRefresh, !Task.isCancelled {
            await activeRefresh.task.value
        }
        return polling.delay(at: nowProvider())
    }

    func reschedulePolling() {
        if pollingTask != nil, !state.isPaused {
            restartPollingLoop(immediateRefresh: false)
        }
    }

    func ensureDailyRefreshLoop() {
        if dailyRefreshTask == nil {
            restartDailyRefreshLoop()
        }
    }

    func restartDailyRefreshLoop() {
        dailyRefreshTask?.cancel()
        dailyRefreshTask = Task { [weak self, nowProvider, dailyRefreshSleep] in
            await DailyRefreshSchedule.run(now: nowProvider, sleep: dailyRefreshSleep) { [weak self] slot in
                await self?.performDailyRefresh(for: slot)
            }
        }
    }

    func performDailyRefresh(for slot: DateComponents) async {
        guard !Task.isCancelled, dailyRefreshSchedule.claim(slot) else { return }
        let requested = slot.hour == 7 ? await morningRequest() : false
        // 消息发送前开始的查询不能反映本次用量。
        await waitForPartialRefresh(requireNewFetch: requested)
        await performRefresh(respectBackoff: true, isDaily: true)
        reschedulePolling()
    }

    func waitForPartialRefresh(requireNewFetch: Bool = false) async {
        while !Task.isCancelled, let activeRefresh {
            if !requireNewFetch, activeRefresh.coversAllProviders, !activeRefresh.task.isCancelled {
                break
            }
            await activeRefresh.task.value
        }
    }

    func performPendingImmediateRefresh() async {
        guard immediateRefreshPending, !Task.isCancelled else { return }
        await waitForPartialRefresh()
        guard !Task.isCancelled, !state.isPaused else {
            return
        }
        immediateRefreshPending = false
        await performScheduledRefresh()
    }

    func performRefresh(respectBackoff: Bool, isDaily: Bool = false, selection: Set<ProviderID>? = nil) async {
        guard isDaily || !state.isPaused, !Task.isCancelled, activeRefresh == nil else {
            return
        }
        let ids = ProviderID.allCases.filter { selection?.contains($0) ?? true }
        let task = Task { await refreshProviders(ids, respectBackoff: respectBackoff) }
        activeRefresh = ActiveRefresh(task: task, coversAllProviders: ids.count == ProviderID.allCases.count)
        await task.value
    }

    func refreshProviders(_ ids: [ProviderID], respectBackoff: Bool) async {
        defer { activeRefresh = nil }
        guard !Task.isCancelled else {
            return
        }
        state.isRefreshing = true
        await publishState()

        let now = nowProvider()
        var didUpdateAnySnapshot = false

        // 顺序遍历各 Provider，避免使用 async let 混排必需与可选任务，且严格隔离单点故障。
        for id in ids {
            guard !Task.isCancelled else {
                break
            }
            let updated = await refreshSingleProvider(id, now: now, respectBackoff: respectBackoff)
            didUpdateAnySnapshot = didUpdateAnySnapshot || updated
        }

        // 同一轮的服务以共同的结束时间计算到期时间，避免因响应时差反复唤醒。
        if !Task.isCancelled {
            let finished = nowProvider()
            for id in ids {
                polling.schedule(id, at: finished, retryAt: state.providers[id]?.nextRetryAt)
            }
        }
        state.isRefreshing = false
        await publishState()

        if didUpdateAnySnapshot {
            await onReloadWidgets()
        }
    }

    func refreshSingleProvider(_ id: ProviderID, now: Date, respectBackoff: Bool) async -> Bool {
        let generation = providerGenerations[id, default: 0]
        var runtime = state.providers[id] ?? ProviderRuntimeState(provider: id)
        guard let provider = providers[id] else {
            runtime.credentialStatus = .missing
            state.providers[id] = runtime
            return false
        }
        if respectBackoff, let nextRetryAt = runtime.nextRetryAt, now < nextRetryAt {
            return false
        }

        let credentialStatus = await provider.detectCredential()
        guard !Task.isCancelled, providerGenerations[id, default: 0] == generation else { return false }
        runtime.credentialStatus = credentialStatus
        guard credentialStatus.isAvailable else {
            runtime.lastError = nil
            runtime.lastErrorMessage = nil
            runtime.consecutiveFailures = 0
            runtime.nextRetryAt = nil
            state.providers[id] = runtime
            return false
        }

        do {
            let snapshot = try await provider.fetchUsage()
            guard !Task.isCancelled, providerGenerations[id, default: 0] == generation else {
                return false
            }
            polling.observe(snapshot, previous: runtime.snapshot, at: nowProvider())
            runtime.snapshot = snapshot
            runtime.lastError = nil
            runtime.lastErrorMessage = nil
            runtime.consecutiveFailures = 0
            runtime.nextRetryAt = nil
            state.providers[id] = runtime
            state.lastUpdatedAt = snapshot.fetchedAt
            return await saveAndEvaluateAlert(snapshot, for: id, generation: generation)
        } catch {
            guard !Task.isCancelled,
                  !(error is CancellationError),
                  providerGenerations[id, default: 0] == generation
            else {
                return false
            }
            recordRefreshFailure(error, for: id, now: now, runtime: runtime)
            return false
        }
    }

    func recordRefreshFailure(_ error: Error, for id: ProviderID, now: Date, runtime: ProviderRuntimeState) {
        var updated = runtime
        updated.consecutiveFailures += 1
        updated.lastError = error as? ProviderError
        updated.lastErrorMessage = error.localizedDescription
        updated.nextRetryAt = now.addingTimeInterval(
            backoffPolicy.delay(forFailureCount: updated.consecutiveFailures)
        )
        state.providers[id] = updated
    }

    func saveAndEvaluateAlert(_ snapshot: UsageSnapshot, for id: ProviderID, generation: UInt64) async -> Bool {
        guard !Task.isCancelled, providerGenerations[id, default: 0] == generation else { return false }
        if let store {
            try? await store.save(snapshot)
        }
        guard !Task.isCancelled, providerGenerations[id, default: 0] == generation else { return false }
        let evaluation = thresholdEvaluator.evaluate(
            snapshot: snapshot,
            settings: alertSettings,
            previousLevel: triggeredAlertLevels[id] ?? .none
        )
        triggeredAlertLevels[id] = evaluation.updatedLevel
        if let alertEvent = evaluation.alertEvent {
            await onAlert(alertEvent)
        }
        return true
    }

    func publishState() async {
        await onStateChange(state)
    }
}

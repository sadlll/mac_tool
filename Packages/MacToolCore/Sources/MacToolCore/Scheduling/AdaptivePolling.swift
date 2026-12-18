import Foundation

/// 仅在本次运行中跟踪各服务的消耗与到期时间。
struct AdaptivePolling {
    private var lastConsumption: [ProviderID: Date] = [:]
    private var deadlines: [ProviderID: Date] = [:]

    mutating func observe(_ snapshot: UsageSnapshot, previous: UsageSnapshot?, at now: Date) {
        guard let previous, previous.provider == snapshot.provider else { return }
        // 有模型分桶时，主窗口只是最紧张分桶的摘要，分桶增减也会改变摘要。
        let consumed: Bool
        if !snapshot.modelQuotas.isEmpty || !previous.modelQuotas.isEmpty {
            consumed = snapshot.modelQuotas.contains { current in
                previous.modelQuotas
                    .contains { $0.id == current.id && $0.remainingPercentage > current.remainingPercentage }
            }
        } else {
            let windows = previous.quotaWindows
            consumed = snapshot.quotaWindows.contains { current in
                windows.contains { $0.id == current.id && $0.usedPercentage < current.usedPercentage }
            }
        }
        if consumed {
            lastConsumption[snapshot.provider] = now
        }
    }

    mutating func clear(_ id: ProviderID, at now: Date) {
        lastConsumption[id] = nil
        schedule(id, at: now, retryAt: nil)
    }

    mutating func schedule(_ id: ProviderID, at now: Date, retryAt: Date?) {
        let elapsed = lastConsumption[id].map { now.timeIntervalSince($0) }
        let active = elapsed.map { (0 ..< 600).contains($0) } ?? false
        let next = now.addingTimeInterval(active ? 60 : 300)
        deadlines[id] = max(next, retryAt ?? next)
    }

    func delay(at now: Date) -> TimeInterval {
        guard let earliest = deadlines.values.min() else { return 300 }
        return max(0, earliest.timeIntervalSince(now))
    }

    func dueProviders(at now: Date) -> Set<ProviderID> {
        Set(deadlines.compactMap { $0.value <= now ? $0.key : nil })
    }
}

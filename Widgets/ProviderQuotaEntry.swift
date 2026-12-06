import MacToolCore
import WidgetKit

/// 单个 Provider 的小组件时间线条目。只承载该服务的缓存快照与展示样式。
struct ProviderQuotaEntry: TimelineEntry {
    let date: Date
    let provider: ProviderID
    let snapshot: UsageSnapshot?
    let style: WidgetDisplayStyle
    var timelineStart: Date?

    /// 仅返回归属当前 Provider 的快照，防止跨服务字段交叉展示。
    var isolatedSnapshot: UsageSnapshot? {
        guard let snapshot, snapshot.provider == provider else {
            return nil
        }
        return snapshot
    }

    var visibleWindows: [QuotaWindow] {
        let windows = isolatedSnapshot?.quotaWindows ?? []
        if provider == .cursor, style == .ring, isolatedSnapshot?.planName == "Plus" {
            return windows.filter { $0.id != "grok_bot_weekly" }
        }
        if provider == .gemini {
            return Array(windows.filter { $0.id == "session_5h" || $0.id == "weekly" }.prefix(2))
        }
        return windows
    }

    func shortWindowTitle(_ window: QuotaWindow, in family: WidgetFamily) -> String {
        let isCursorRing = provider == .cursor && style == .ring
        return switch window.id {
        case "monthly_total" where isCursorRing:
            String(localized: "cursor")
        case "monthly_api" where isCursorRing:
            String(localized: "other")
        case "grok_bot_weekly" where isCursorRing:
            String(localized: "bot")
        case "session_5h":
            String(localized: "5 小时")
        case "weekly":
            String(localized: "周额度")
        case "monthly_total":
            String(localized: "本月总计")
        case "monthly_api":
            String(localized: "API 额度")
        case "grok_bot_weekly" where family == .systemSmall:
            String(localized: "Grok 周")
        default:
            window.label
        }
    }

    func resetTime(endingAt resetAt: Date?) -> WidgetResetSchedule.Display? {
        WidgetResetSchedule.display(endingAt: resetAt, at: date, timelineStart: timelineStart)
    }

    func showsReset(for window: QuotaWindow, in family: WidgetFamily, windowCount: Int) -> Bool {
        !(style == .bar && family == .systemSmall && windowCount > 2 && window.id == "monthly_api")
    }

    func timeline(family: WidgetFamily) -> Timeline<Self> {
        let windows = visibleWindows
        let resetDates = windows.compactMap { window in
            showsReset(for: window, in: family, windowCount: windows.count) ? window.resetAt : nil
        }
        let updates = WidgetResetSchedule.updates(after: date, resetDates: resetDates).map { update in
            Self(date: update, provider: provider, snapshot: isolatedSnapshot, style: style, timelineStart: date)
        }
        return Timeline(entries: [self] + updates, policy: .never)
    }
}

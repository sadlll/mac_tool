import Foundation

/// 解析 Gemini 网页用量页 SSR 预加载数据及同源 GraphQL JSON 的纯函数解析器。
///
/// 注意：数据源为 Google Gemini 非官方网页端点 `https://gemini.google.com/usage`
/// （SSR `<script type="application/json" data-bg3-relay-preload>` 中的 `getUsageInfo` 负载，
/// 与 `GEMINI_WEB_GRAPHQL/executeQuery` 返回结构同源，且不依赖易变的静态 `query_signature` Hash）。
/// 非官方接口格式可能随服务端更新变化；格式变化时返回明确的 `ProviderError.unsupportedFormat`，不崩溃。
public struct GeminiUsageParser: Sendable {
    /// 创建 Gemini 用量解析器。
    public init() {}

    /// 将 `/usage` SSR HTML 或直接的 GraphQL JSON 响应字节解析为脱敏后的 `UsageSnapshot`。
    public func parse(data: Data, fetchedAt: Date = Date()) throws -> UsageSnapshot {
        guard let text = String(data: data, encoding: .utf8) else {
            throw ProviderError.unsupportedFormat("Gemini 响应不是有效的 UTF-8 文本")
        }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ProviderError.unsupportedFormat("Gemini 响应内容为空")
        }

        let envelopes: [GeminiGraphQLEnvelope] = if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
            decodeGraphQLEnvelopes(from: Data(trimmed.utf8))
        } else {
            extractPreloadEnvelopes(from: text)
        }

        var sawDisabledLimits = false
        for envelope in envelopes {
            guard let viewer = envelope.data?.viewer else {
                continue
            }
            if let usageInfo = viewer.usageLimits?.rpcs?.getUsageInfo {
                return try makeSnapshot(from: usageInfo, fetchedAt: fetchedAt)
            }
            if viewer.canSeeUsageLimits == false || viewer.usageLimitsIsExplicitNull {
                sawDisabledLimits = true
            }
        }

        if sawDisabledLimits {
            throw ProviderError.unsupportedFormat("当前 Gemini 账号暂未开通额度限额展示")
        }

        if Self.looksLikeSignInHTML(text) {
            throw ProviderError.unauthorized
        }

        throw ProviderError.unsupportedFormat("未在 Gemini 用量响应中找到有效的 getUsageInfo 额度数据")
    }

    /// 判断 HTML 文本是否指向 Google 登录跳转页或登录表单页。
    static func looksLikeSignInHTML(_ html: String) -> Bool {
        let lowercased = html.lowercased()

        // 已登录的 Gemini 应用壳即便包含侧边栏账号菜单链接，也属于格式变更而非登录态失效。
        let geminiAppShellMarkers = [
            "bardchatui",
            "data-bg3-relay-preload",
        ]
        if geminiAppShellMarkers.contains(where: { lowercased.contains($0) }) {
            return false
        }

        let hasSignInForm = lowercased.contains("id=\"identifierid\"")
            || lowercased.contains("name=\"identifier\"")
            || (
                lowercased.contains("<form") && (
                    lowercased.contains("accounts.google.com/v3/signin")
                        || lowercased.contains("accounts.google.com/servicelogin")
                        || lowercased.contains("accounts.google.com/interactivelogin")
                )
            )
        if hasSignInForm {
            return true
        }

        // 含 WIZ_global_data 且不存在登录表单时，避免将已登录页面中的 AccountChooser / SignOutOptions 误判为登录页。
        if lowercased.contains("wiz_global_data") {
            return false
        }

        let directSignInMarkers = [
            "accounts.google.com/servicelogin",
            "accounts.google.com/v3/signin",
            "accounts.google.com/interactivelogin",
        ]
        return directSignInMarkers.contains { lowercased.contains($0) }
    }

    private func makeSnapshot(from payload: GeminiUsageInfoPayload, fetchedAt: Date) throws -> UsageSnapshot {
        var primaryWindow: QuotaWindow?
        var secondaryWindow: QuotaWindow?
        var billingSummary: String?

        for pool in payload.pools ?? [] {
            guard let poolType = pool.poolType?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() else {
                continue
            }

            switch poolType {
            case "GXU_FIVE_HOURLY":
                let usedPercentage = try parseUsedPercentage(pool.percentageUsed, poolType: poolType)
                let resetAt = parseISO8601Date(pool.gxu?.windowRefreshesAt)
                primaryWindow = QuotaWindow(
                    id: "session_5h",
                    label: "5 小时会话",
                    usedPercentage: usedPercentage,
                    resetAt: resetAt
                )
            case "GXU_WEEKLY":
                let usedPercentage = try parseUsedPercentage(pool.percentageUsed, poolType: poolType)
                let resetAt = parseISO8601Date(pool.gxu?.windowRefreshesAt)
                secondaryWindow = QuotaWindow(
                    id: "weekly",
                    label: "周额度",
                    usedPercentage: usedPercentage,
                    resetAt: resetAt
                )
            case "OVERAGE_CREDITS":
                let remaining = pool.remainingCredits?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !remaining.isEmpty {
                    billingSummary = "额外 AI Credits 剩余 \(remaining)"
                }
            default:
                continue
            }
        }

        guard primaryWindow != nil || secondaryWindow != nil else {
            throw ProviderError.unsupportedFormat("Gemini 响应缺少 5 小时或周额度窗口数据")
        }

        return UsageSnapshot(
            provider: .gemini,
            fetchedAt: fetchedAt,
            planName: formatPlanName(payload.subscriptionTier),
            primaryWindow: primaryWindow,
            secondaryWindow: secondaryWindow,
            modelQuotas: [],
            billingSummary: billingSummary
        )
    }

    private func parseUsedPercentage(_ rawFraction: Double?, poolType: String) throws -> Double {
        guard let rawFraction, rawFraction.isFinite, rawFraction >= 0 else {
            throw ProviderError.unsupportedFormat("Gemini \(poolType) 缺少合法的 percentageUsed 数值")
        }
        return min(max(rawFraction * 100.0, 0), 100)
    }

    private func parseISO8601Date(_ rawTimestamp: String?) -> Date? {
        guard let timestamp = rawTimestamp?.trimmingCharacters(in: .whitespacesAndNewlines),
              !timestamp.isEmpty
        else {
            return nil
        }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(timestamp))
            ?? (try? Date.ISO8601FormatStyle().parse(timestamp))
    }

    private func formatPlanName(_ rawTier: String?) -> String? {
        guard let raw = rawTier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty
        else {
            return nil
        }
        switch raw.uppercased() {
        case "TIER1", "PRO":
            return "Pro"
        case "TIER2", "ULTRA":
            return "Ultra"
        case "TIER_HELIUM", "PLUS":
            return "Plus"
        case "FREE", "TIER0":
            return "Free"
        default:
            return raw
        }
    }

    private func extractPreloadEnvelopes(from html: String) -> [GeminiGraphQLEnvelope] {
        var result: [GeminiGraphQLEnvelope] = []
        let decoder = JSONDecoder()
        var searchStart = html.startIndex

        while let scriptOpen = html.range(
            of: "<script",
            options: [.caseInsensitive],
            range: searchStart ..< html.endIndex
        ) {
            guard let tagClose = html.range(of: ">", range: scriptOpen.upperBound ..< html.endIndex),
                  let scriptClose = html.range(
                      of: "</script>",
                      options: [.caseInsensitive],
                      range: tagClose.upperBound ..< html.endIndex
                  )
            else {
                break
            }

            let openTag = html[scriptOpen.lowerBound ..< tagClose.upperBound].lowercased()
            let content = html[tagClose.upperBound ..< scriptClose.lowerBound]
                .trimmingCharacters(in: .whitespacesAndNewlines)

            searchStart = scriptClose.upperBound

            guard openTag.contains("data-bg3-relay-preload"),
                  openTag.contains("application/json"),
                  !content.isEmpty,
                  let blockData = content.data(using: .utf8),
                  let preloadBlock = try? decoder.decode(GeminiPreloadBlock.self, from: blockData)
            else {
                continue
            }

            for event in preloadBlock.events ?? [] {
                guard let chunk = event.chunk?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !chunk.isEmpty,
                      let chunkData = chunk.data(using: .utf8)
                else {
                    continue
                }
                result.append(contentsOf: decodeGraphQLEnvelopes(from: chunkData))
            }
        }

        return result
    }

    private func decodeGraphQLEnvelopes(from data: Data) -> [GeminiGraphQLEnvelope] {
        let decoder = JSONDecoder()
        if let array = try? decoder.decode([GeminiGraphQLEnvelope].self, from: data) {
            return array
        }
        if let single = try? decoder.decode(GeminiGraphQLEnvelope.self, from: data) {
            return [single]
        }
        return []
    }
}

private struct GeminiPreloadBlock: Decodable {
    let events: [GeminiPreloadEvent]?
}

private struct GeminiPreloadEvent: Decodable {
    let chunk: String?
}

private struct GeminiGraphQLEnvelope: Decodable {
    let data: GeminiGraphQLData?
}

private struct GeminiGraphQLData: Decodable {
    let viewer: GeminiGraphQLViewer?
}

private struct GeminiGraphQLViewer: Decodable {
    let canSeeUsageLimits: Bool?
    let usageLimits: GeminiUsageLimitsNode?
    let usageLimitsIsExplicitNull: Bool

    enum CodingKeys: String, CodingKey {
        case canSeeUsageLimits
        case usageLimits = "if_can_see_usage_limits"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        canSeeUsageLimits = try container.decodeIfPresent(Bool.self, forKey: .canSeeUsageLimits)
        if container.contains(.usageLimits) {
            let isNull = (try? container.decodeNil(forKey: .usageLimits)) ?? false
            usageLimitsIsExplicitNull = isNull
            usageLimits = isNull ? nil : try container.decodeIfPresent(
                GeminiUsageLimitsNode.self,
                forKey: .usageLimits
            )
        } else {
            usageLimitsIsExplicitNull = false
            usageLimits = nil
        }
    }
}

private struct GeminiUsageLimitsNode: Decodable {
    let rpcs: GeminiUsageRPCs?
}

private struct GeminiUsageRPCs: Decodable {
    let getUsageInfo: GeminiUsageInfoPayload?
}

private struct GeminiUsageInfoPayload: Decodable {
    let subscriptionTier: String?
    let pools: [GeminiUsagePool]?
    let useOverageAiCredits: Bool?
}

private struct GeminiUsagePool: Decodable {
    let poolType: String?
    let percentageUsed: Double?
    let remainingCredits: String?
    let gxu: GeminiGXUWindow?

    enum CodingKeys: String, CodingKey {
        case poolType
        case percentageUsed
        case remainingCredits
        case gxu
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        poolType = try container.decodeIfPresent(String.self, forKey: .poolType)
        percentageUsed = try container.decodeIfPresent(Double.self, forKey: .percentageUsed)
        gxu = try container.decodeIfPresent(GeminiGXUWindow.self, forKey: .gxu)
        if let stringValue = try? container.decodeIfPresent(String.self, forKey: .remainingCredits) {
            remainingCredits = stringValue
        } else if let intValue = try? container.decodeIfPresent(Int.self, forKey: .remainingCredits) {
            remainingCredits = String(intValue)
        } else {
            remainingCredits = nil
        }
    }
}

private struct GeminiGXUWindow: Decodable {
    let windowRefreshesAt: String?
}

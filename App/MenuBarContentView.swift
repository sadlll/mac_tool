import AppKit
import MacToolCore
import SwiftUI

struct MenuBarContentView: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("mac_tool")
                    .font(.headline)
                Spacer()
                if model.schedulerState.isRefreshing {
                    ProgressView()
                        .controlSize(.small)
                } else if model.schedulerState.isPaused {
                    Text("已暂停")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            ForEach(ProviderID.allCases) { provider in
                ProviderStatusRow(
                    provider: provider,
                    runtimeState: model.schedulerState.providers[provider],
                    onSelectAccountsTab: {
                        model.selectedSettingsTab = .accounts
                    }
                )
            }

            Divider()

            HStack(spacing: 12) {
                Button("立即刷新") {
                    Task {
                        await model.refreshNow()
                    }
                }
                .disabled(model.schedulerState.isRefreshing)

                Spacer()

                Button("检查更新…") {
                    model.updater.checkForUpdates()
                }

                SettingsLink {
                    Text("设置…")
                }

                Button("退出") {
                    NSApplication.shared.terminate(nil)
                }
            }
            .buttonStyle(.borderless)
        }
        .padding(14)
        .frame(width: 320)
    }
}

private struct ProviderStatusRow: View {
    let provider: ProviderID
    let runtimeState: ProviderRuntimeState?
    let onSelectAccountsTab: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(provider.displayName)
                    .font(.subheadline.weight(.medium))
                if let planName = runtimeState?.snapshot?.planName {
                    Text(planName)
                        .font(.caption2)
                        .lineLimit(1)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(.quaternary, in: Capsule())
                }
                Spacer()
                if let fetchedAt = runtimeState?.snapshot?.fetchedAt {
                    let time = Text(fetchedAt, format: .dateTime.month(.defaultDigits).day().hour().minute())
                    Text("上次成功 \(time)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: true, vertical: false)
                } else if refreshIssue == nil {
                    Text("暂未同步")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }

            if let refreshIssue {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(refreshIssue)
                        .font(.caption)
                        .foregroundStyle(isCalmMissingGemini ? Color.secondary : Color.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    if showsGeminiLoginLink {
                        Spacer(minLength: 4)
                        SettingsLink {
                            Text("前往设置登录")
                                .font(.caption)
                        }
                        .buttonStyle(.link)
                        .simultaneousGesture(
                            TapGesture().onEnded {
                                onSelectAccountsTab()
                            }
                        )
                    }
                }
            }

            if let snapshot = runtimeState?.snapshot {
                if !snapshot.modelQuotas.isEmpty {
                    ForEach(snapshot.modelQuotas) { modelQuota in
                        quotaProgressRow(
                            title: modelQuota.modelName,
                            remainingPercentage: modelQuota.remainingPercentage,
                            resetAt: modelQuota.resetAt
                        )
                    }
                } else {
                    ForEach(snapshot.quotaWindows) { window in
                        quotaProgressRow(
                            title: window.label,
                            remainingPercentage: window.remainingPercentage,
                            resetAt: window.resetAt
                        )
                    }
                }
                if provider == .gemini, let summary = snapshot.billingSummary, !summary.isEmpty {
                    Text(summary)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var geminiPresentation: GeminiSessionPresentation? {
        guard provider == .gemini else {
            return nil
        }
        return GeminiSessionPresentation(runtimeState: runtimeState)
    }

    private var isCalmMissingGemini: Bool {
        geminiPresentation?.menuBarState == .unauthenticated
    }

    private var showsGeminiLoginLink: Bool {
        geminiPresentation?.showsLoginGuidance == true
    }

    private var refreshIssue: LocalizedStringKey? {
        if let geminiPresentation {
            switch geminiPresentation.menuBarState {
            case .unauthenticated:
                return "未登录 Gemini"
            case .expired:
                return "登录已过期，请重新登录"
            case .invalidSession:
                return "Gemini 会话无效，请重新登录"
            case let .error(message):
                return "拉取失败：\(message)"
            case .healthy:
                return nil
            }
        }

        switch runtimeState?.credentialStatus {
        case .missing:
            return "未检测到凭据"
        case .invalid:
            return "凭据无效，请在原工具中重新登录"
        case .available:
            guard let message = runtimeState?.lastErrorMessage else {
                return nil
            }
            return "拉取失败：\(message)"
        case nil:
            return nil
        }
    }

    private func quotaProgressRow(title: String, remainingPercentage: Double, resetAt: Date?) -> some View {
        let color = progressColor(forRemaining: remainingPercentage)
        return VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Text("剩 \(Int(remainingPercentage.rounded()))%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(color)
                if let resetAt, resetAt > Date() {
                    Text("·")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Text(resetAt, style: .relative)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            ProgressView(value: remainingPercentage, total: 100)
                .tint(color)
        }
    }

    private func progressColor(forRemaining remainingPercentage: Double) -> Color {
        if remainingPercentage <= 5 {
            return .red
        }
        if remainingPercentage <= 20 {
            return .orange
        }
        return .accentColor
    }
}

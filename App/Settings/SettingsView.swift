import MacToolCore
import SwiftUI

/// 主应用设置窗口。
struct SettingsView: View {
    @Bindable var settings: SettingsStore
    @Bindable var model: AppModel
    @Bindable var updater: UpdateController

    var body: some View {
        TabView(selection: $model.selectedSettingsTab) {
            generalTab
                .tabItem {
                    Label("通用", systemImage: "gearshape")
                }
                .tag(SettingsTab.general)

            alertsTab
                .tabItem {
                    Label("提醒", systemImage: "bell")
                }
                .tag(SettingsTab.alerts)

            accountsTab
                .tabItem {
                    Label("账户关联", systemImage: "person.badge.key")
                }
                .tag(SettingsTab.accounts)

            updatesTab
                .tabItem {
                    Label("更新", systemImage: "arrow.down.circle")
                }
                .tag(SettingsTab.updates)
        }
        .frame(width: 480, height: 440)
        .padding(16)
    }

    private var generalTab: some View {
        Form {
            Toggle(
                "登录 macOS 时自动启动",
                isOn: Binding(
                    get: { settings.launchAtLogin },
                    set: { settings.setLaunchAtLogin($0) }
                )
            )

            if let error = settings.launchAtLoginError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            Picker("刷新间隔", selection: $settings.refreshInterval) {
                ForEach(RefreshInterval.allCases) { interval in
                    Text(interval.displayName).tag(interval)
                }
            }
            .onChange(of: settings.refreshInterval) { _, newValue in
                Task {
                    await model.applyRefreshInterval(newValue)
                }
            }

            Text("系统睡眠或锁屏时会自动暂停轮询，唤醒后立即刷新一次。")
                .font(.caption)
                .foregroundStyle(.secondary)

            MorningRequestSection()
        }
        .formStyle(.grouped)
    }

    private var alertsTab: some View {
        Form {
            Toggle("开启额度阈值本地通知", isOn: $settings.alertSettings.isEnabled)
                .onChange(of: settings.alertSettings) { _, newValue in
                    Task {
                        await model.applyAlertSettings(newValue)
                    }
                }

            Stepper(
                value: $settings.alertSettings.warningPercentage,
                in: 10 ... min(95, settings.alertSettings.criticalPercentage),
                step: 5
            ) {
                HStack {
                    Text("预警阈值")
                    Spacer()
                    Text("\(Int(settings.alertSettings.warningPercentage))%")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(!settings.alertSettings.isEnabled)

            Stepper(
                value: $settings.alertSettings.criticalPercentage,
                in: max(settings.alertSettings.warningPercentage, 50) ... 100,
                step: 5
            ) {
                HStack {
                    Text("紧急阈值")
                    Spacer()
                    Text("\(Int(settings.alertSettings.criticalPercentage))%")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(!settings.alertSettings.isEnabled)
        }
        .formStyle(.grouped)
    }

    private var accountsTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Codex、Antigravity 与 Cursor 仅只读检测本机登录态；Gemini 使用 mac_tool 自管钥匙串保存网页会话。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            List(ProviderID.allCases) { provider in
                HStack {
                    Text(provider.displayName)
                        .font(.body.weight(.medium))
                    Spacer()
                    Text(credentialLabel(for: provider))
                        .font(.caption)
                        .foregroundStyle(isGeminiExpired(provider) ? .orange : .secondary)
                }
            }
            .listStyle(.inset)
            .frame(minHeight: 112)

            GeminiSessionSettingsSection(model: model)

            HStack {
                Spacer()
                Button("重新检测") {
                    Task {
                        await model.detectCredentials()
                    }
                }
            }
        }
    }

    private var updatesTab: some View {
        Form {
            Toggle("每天自动检查更新", isOn: $updater.automaticallyChecksForUpdates)

            Toggle("发现新版本时自动下载并安装", isOn: $updater.automaticallyDownloadsUpdates)
                .disabled(!updater.automaticallyChecksForUpdates)

            HStack {
                Text("当前版本")
                Spacer()
                Text(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            HStack {
                Spacer()
                Button("立即检查更新…") {
                    updater.checkForUpdates()
                }
            }

            Text("仅接收稳定版更新；安装包在安装前会自动通过 EdDSA 签名校验。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
    }

    private func isGeminiExpired(_ provider: ProviderID) -> Bool {
        guard provider == .gemini else {
            return false
        }
        return GeminiSessionPresentation(runtimeState: model.schedulerState.providers[.gemini])
            .menuBarState == .expired
    }

    private func credentialLabel(for provider: ProviderID) -> String {
        guard let runtime = model.schedulerState.providers[provider] else {
            return String(localized: "未检测")
        }
        if provider == .gemini {
            let presentation = GeminiSessionPresentation(runtimeState: runtime)
            switch presentation.settingsStatus {
            case .undetected:
                return String(localized: "未检测")
            case .unauthenticated:
                return String(localized: "未登录")
            case let .signedIn(source):
                return String(localized: "已登录（\(source)）")
            case .expired:
                return String(localized: "会话已过期")
            case let .invalid(reason):
                return String(localized: "会话无效：\(reason)")
            }
        }
        switch runtime.credentialStatus {
        case let .available(source):
            return String(localized: "已关联（\(source)）")
        case .missing:
            return String(localized: "未检测到凭据")
        case let .invalid(reason):
            return String(localized: "无效：\(reason)")
        }
    }
}

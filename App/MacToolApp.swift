import AppKit
import MacToolCore
import Observation
import SwiftUI
import WidgetKit

/// 设置窗口标签页标识。
enum SettingsTab: Hashable {
    case general
    case alerts
    case accounts
    case updates
}

/// 主应用状态模型，桥接统一调度器、电源监听、通知服务与 SwiftUI 界面。
@MainActor
@Observable
final class AppModel {
    private static let widgetKinds = [
        "CodexQuotaWidgetV2",
        "AntigravityQuotaWidget",
        "CursorQuotaWidgetV2",
        "GeminiQuotaWidgetV1",
    ]

    /// 调度器发布的最新状态。
    var schedulerState = SchedulerState()
    /// 设置窗口当前选中的标签页。
    var selectedSettingsTab: SettingsTab = .general
    /// 是否正在展示按需创建的 Gemini 网页登录窗口。
    private(set) var isGeminiWebLoginActive = false

    let settings: SettingsStore
    let updater: UpdateController
    private let geminiSessionStore: any GeminiSessionStore
    private let powerMonitor = WorkspacePowerMonitor()
    private let notificationService = QuotaNotificationService()
    private var scheduler: UsageScheduler?
    private var geminiLoginCoordinator: GeminiWebLoginCoordinator?
    private var geminiWebLoginController: GeminiWebLoginWindowController?
    private var hasStarted = false

    init(
        settings: SettingsStore = SettingsStore(),
        updater: UpdateController = UpdateController(),
        geminiSessionStore: any GeminiSessionStore = KeychainGeminiSessionStore()
    ) {
        self.settings = settings
        self.updater = updater
        self.geminiSessionStore = geminiSessionStore
    }

    /// 启动调度器与系统事件监听（幂等，仅首次生效）。
    func startIfNeeded() async {
        guard !hasStarted else {
            return
        }
        hasStarted = true

        #if !DEBUG
            await WidgetUpgradeRecovery.refreshInstalledWidget()
        #endif

        let store: SnapshotStore? = AppGroupConfig.snapshotsDirectoryURL().map {
            SnapshotStore(directoryURL: $0)
        }

        let notificationService = notificationService
        let widgetKinds = Self.widgetKinds

        let scheduler = UsageScheduler(
            providers: [
                CodexProvider(),
                AntigravityProvider(),
                CursorProvider(),
                GeminiProvider(sessionStore: geminiSessionStore),
            ],
            store: store,
            refreshInterval: settings.refreshInterval,
            alertSettings: settings.alertSettings,
            morningRequest: { await MorningRequest.run() },
            onStateChange: { @MainActor [weak self] newState in
                self?.schedulerState = newState
            },
            onAlert: { event in
                await notificationService.send(event)
            },
            onReloadWidgets: {
                for kind in widgetKinds {
                    WidgetCenter.shared.reloadTimelines(ofKind: kind)
                }
            }
        )
        self.scheduler = scheduler

        if settings.alertSettings.isEnabled {
            await notificationService.requestAuthorizationIfNeeded()
        }

        observePowerChanges(for: scheduler)
        await scheduler.start()
    }

    private func observePowerChanges(for scheduler: UsageScheduler) {
        powerMonitor.start(
            onModeChange: { mode in
                switch mode {
                case .running:
                    await scheduler.resumeAndRefresh()
                case .dailyOnly:
                    await scheduler.pausePollingOnly()
                case .sleeping:
                    await scheduler.pause()
                }
            },
            onClockChange: {
                await scheduler.systemClockDidChange()
            }
        )
    }

    /// 立即手动刷新所有已接入的服务。
    func refreshNow() async {
        await scheduler?.refreshNow()
    }

    /// 重新检测本机各服务的登录凭据。
    func detectCredentials() async {
        await scheduler?.detectAllCredentials()
    }

    /// 将刷新间隔变更同步到调度器。
    func applyRefreshInterval(_ interval: RefreshInterval) async {
        await scheduler?.updateRefreshInterval(interval)
    }

    /// 将阈值提醒变更同步到调度器。
    func applyAlertSettings(_ alertSettings: AlertThresholdSettings) async {
        if alertSettings.isEnabled {
            await notificationService.requestAuthorizationIfNeeded()
        }
        await scheduler?.updateAlertSettings(alertSettings)
    }

    /// 按需弹出原生 `WKWebView` 登录窗口；登录完成或取消后自动销毁窗口与 WebKit 资源。
    func presentGeminiWebLogin(
        onOutcome: @escaping (GeminiWebLoginOutcome) -> Void,
        onRefreshCompleted: (() -> Void)? = nil
    ) {
        if let controller = geminiWebLoginController {
            controller.present()
            return
        }

        let coordinator = resolveGeminiLoginCoordinator()
        isGeminiWebLoginActive = true
        let controller = GeminiWebLoginWindowController(
            coordinator: coordinator,
            onFinish: { [weak self] outcome in
                self?.geminiWebLoginController = nil
                self?.isGeminiWebLoginActive = false
                onOutcome(outcome)
            },
            onRefreshCompleted: onRefreshCompleted
        )
        geminiWebLoginController = controller
        controller.present()
    }

    /// 导入 Gemini 网页会话 Cookie 并立即刷新 Gemini 额度。
    func importGeminiCookie(_ rawInput: String) async throws {
        geminiWebLoginController?.cancelAndClose()
        try await resolveGeminiLoginCoordinator().importManualCookie(rawInput)
    }

    /// 退出 Gemini 登录：关闭可能打开的登录窗口、清除自管钥匙串会话并清理运行时状态与共享快照。
    func signOutGemini() async throws {
        geminiWebLoginController?.cancelAndClose()
        try await resolveGeminiLoginCoordinator().signOut()
    }

    private func resolveGeminiLoginCoordinator() -> GeminiWebLoginCoordinator {
        if let existing = geminiLoginCoordinator {
            return existing
        }
        let coordinator = GeminiWebLoginCoordinator(
            sessionStore: geminiSessionStore,
            onRefreshGemini: { @MainActor [weak self] in
                await self?.scheduler?.refreshProvider(.gemini)
            },
            onClearGeminiState: { @MainActor [weak self] in
                await self?.scheduler?.clearProviderState(for: .gemini)
            }
        )
        geminiLoginCoordinator = coordinator
        return coordinator
    }
}

@main
struct MacToolApp: App {
    @State private var model: AppModel

    init() {
        let appModel = AppModel()
        _model = State(initialValue: appModel)
        Task { @MainActor in
            await appModel.startIfNeeded()
        }
    }

    var body: some Scene {
        MenuBarExtra("mac_tool", systemImage: "gauge.with.dots.needle.67percent") {
            MenuBarContentView(model: model)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(settings: model.settings, model: model, updater: model.updater)
        }
    }
}

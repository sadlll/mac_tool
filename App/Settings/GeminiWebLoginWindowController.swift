import AppKit
import Foundation
import MacToolCore
import os
import WebKit

/// 按需创建的原生 `WKWebView` 登录窗口控制器（登录完成或窗口关闭后立即彻底销毁）。
///
/// 遵循 ADR 0007 与低资源占用约束：
/// - 仅在用户点击「登录 Gemini…」时才实例化，平时不驻留任何 `WKWebView` 或 WebKit 进程；
/// - 仅允许导航至 Google / Gemini 交互式登录白名单域名，拒绝非 HTTPS 与任意第三方站点；
/// - 使用 `.nonPersistent()` 数据存储，不向 WebKit 磁盘目录落盘 Cookie 或缓存；
/// - 登录完成或用户关闭窗口后立即解除代理、移除视图、清空临时数据存储并置空全部引用，
///   并在销毁窗口后再异步触发 Gemini 刷新。
@MainActor
final class GeminiWebLoginWindowController: NSObject {
    private static let logger = Logger(subsystem: "com.sadlll.mac-tool", category: "GeminiWebLogin")

    private let coordinator: GeminiWebLoginCoordinator
    private var onFinish: ((GeminiWebLoginOutcome) -> Void)?
    private var onRefreshCompleted: (() -> Void)?

    private var window: NSWindow?
    private var statusBar: GeminiWebLoginStatusBar?
    private var webView: WKWebView?
    private var websiteDataStore: WKWebsiteDataStore?
    private var urlObservation: NSKeyValueObservation?
    private var progressObservation: NSKeyValueObservation?
    private var inspectionTask: Task<Void, Never>?
    private var usageCookiePollTask: Task<Void, Never>?
    private var activeAttemptID: UUID?
    private var needsReinspection = false
    private var hasFinished = false

    init(
        coordinator: GeminiWebLoginCoordinator,
        onFinish: @escaping (GeminiWebLoginOutcome) -> Void,
        onRefreshCompleted: (() -> Void)? = nil
    ) {
        self.coordinator = coordinator
        self.onFinish = onFinish
        self.onRefreshCompleted = onRefreshCompleted
        super.init()
    }

    /// 展示并激活登录窗口；若窗口已打开则直接置前。
    func present() {
        if let existingWindow = window {
            NSApp.activate()
            existingWindow.makeKeyAndOrderFront(nil)
            return
        }

        guard let loginURL = GeminiWebLoginCoordinator.loginURL else {
            finishAndTeardown(
                outcome: .failed(String(localized: "Gemini 登录地址配置无效")),
                closeWindow: false
            )
            return
        }

        let dataStore = WKWebsiteDataStore.nonPersistent()
        let webView = GeminiWebLoginStatusBar.makeLoginWebView(
            dataStore: dataStore,
            navigationDelegate: self,
            uiDelegate: self
        )
        let statusBar = GeminiWebLoginStatusBar { [weak self] in
            self?.reloadLoginPage()
        }
        statusBar.showLoading(message: String(localized: "正在加载 Google 登录页…"), progress: 0.1)
        let window = GeminiWebLoginStatusBar.makeLoginWindow(
            contentView: statusBar.wrapWebView(webView),
            delegate: self
        )

        websiteDataStore = dataStore
        self.statusBar = statusBar
        self.webView = webView
        self.window = window
        observeWebViewState(on: webView)

        Self.logger.info("按需打开 Gemini 原生网页登录窗口")
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)

        Task { @MainActor [weak self, coordinator] in
            let attemptID = await coordinator.beginLogin()
            guard let self, !hasFinished else {
                await coordinator.cancelLogin(attemptID: attemptID)
                return
            }
            activeAttemptID = attemptID
            self.webView?.load(URLRequest(url: loginURL))
        }
    }

    /// 主动取消并销毁登录窗口（例如用户点击退出登录时调用）。
    func cancelAndClose() {
        guard !hasFinished else {
            return
        }
        cancelActiveAttemptIfNeeded()
        finishAndTeardown(outcome: .cancelled, closeWindow: true)
    }

    private func reloadLoginPage() {
        guard !hasFinished,
              let webView,
              let targetURL = webView.url ?? GeminiWebLoginCoordinator.loginURL
        else {
            return
        }
        statusBar?.showLoading(message: String(localized: "正在加载 Google 登录页…"), progress: 0.1)
        webView.load(URLRequest(url: targetURL))
    }

    private func cancelActiveAttemptIfNeeded() {
        guard let attemptID = activeAttemptID else {
            return
        }
        activeAttemptID = nil
        Task { [coordinator] in
            await coordinator.cancelLogin(attemptID: attemptID)
        }
    }

    private func scheduleNavigationInspection() {
        guard !hasFinished,
              let webView,
              let attemptID = activeAttemptID,
              let currentURL = webView.url,
              GeminiWebLoginCoordinator.isLoggedInUsageURL(currentURL),
              let dataStore = websiteDataStore
        else {
            return
        }

        if inspectionTask != nil {
            needsReinspection = true
            return
        }

        inspectionTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            defer {
                self.inspectionTask = nil
                if self.needsReinspection, !self.hasFinished {
                    self.needsReinspection = false
                    self.scheduleNavigationInspection()
                }
            }
            await performInspection(attemptID: attemptID, url: currentURL, dataStore: dataStore)
        }
    }

    private func performInspection(attemptID: UUID, url: URL, dataStore: WKWebsiteDataStore) async {
        let cookies = await dataStore.httpCookieStore.allCookies()
        guard !Task.isCancelled, !hasFinished, activeAttemptID == attemptID else {
            return
        }

        do {
            let evaluation = try await coordinator.evaluateNavigation(
                url: url,
                cookies: cookies,
                attemptID: attemptID
            )
            guard !hasFinished, evaluation == .completed else {
                return
            }
            Self.logger.info("Gemini 网页登录完成，立即关闭并销毁 WebView")
            let refreshCompleted = onRefreshCompleted
            onRefreshCompleted = nil
            activeAttemptID = nil
            finishAndTeardown(outcome: .completed, closeWindow: true)
            Task { @MainActor [coordinator] in
                await coordinator.refreshAfterLogin()
                refreshCompleted?()
            }
        } catch {
            guard !hasFinished else {
                return
            }
            Self.logger.error("保存 Gemini 网页会话失败：\(error.localizedDescription, privacy: .private)")
            activeAttemptID = nil
            finishAndTeardown(outcome: .failed(error.localizedDescription), closeWindow: true)
        }
    }

    private func finishAndTeardown(outcome: GeminiWebLoginOutcome, closeWindow: Bool) {
        guard !hasFinished else {
            return
        }
        hasFinished = true
        activeAttemptID = nil
        onRefreshCompleted = nil

        urlObservation?.invalidate()
        urlObservation = nil
        progressObservation?.invalidate()
        progressObservation = nil
        inspectionTask?.cancel()
        inspectionTask = nil
        usageCookiePollTask?.cancel()
        usageCookiePollTask = nil
        statusBar?.teardown()
        statusBar = nil

        if let webView {
            webView.stopLoading()
            webView.navigationDelegate = nil
            webView.uiDelegate = nil
            webView.removeFromSuperview()
        }
        webView = nil

        if let dataStore = websiteDataStore {
            dataStore.removeData(
                ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
                modifiedSince: .distantPast
            ) {}
        }
        websiteDataStore = nil

        if let window {
            window.delegate = nil
            window.contentView = nil
            if closeWindow {
                window.close()
            } else {
                window.orderOut(nil)
            }
        }
        window = nil

        let callback = onFinish
        onFinish = nil
        callback?(outcome)
    }
}

private extension GeminiWebLoginWindowController {
    func observeWebViewState(on webView: WKWebView) {
        urlObservation = webView.observe(\.url, options: [.new]) { [weak self] observedWebView, _ in
            Task { @MainActor [weak self, weak observedWebView] in
                guard let self, let observedWebView else {
                    return
                }
                handleURLChange(observedWebView.url)
            }
        }
        progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] observedWebView, _ in
            Task { @MainActor [weak self, weak observedWebView] in
                guard let self, let observedWebView, !hasFinished else {
                    return
                }
                statusBar?.updateProgress(observedWebView.estimatedProgress)
            }
        }
    }

    func handleURLChange(_ url: URL?) {
        guard !hasFinished else {
            return
        }
        if GeminiWebLoginCoordinator.isLoggedInUsageURL(url) {
            statusBar?.showLoading(
                message: String(localized: "正在完成登录并同步额度…"),
                progress: webView?.estimatedProgress ?? 0.5
            )
            scheduleNavigationInspection()
            startUsageCookiePollingIfNeeded()
        } else {
            usageCookiePollTask?.cancel()
            usageCookiePollTask = nil
        }
    }

    func startUsageCookiePollingIfNeeded() {
        guard !hasFinished, usageCookiePollTask == nil else {
            return
        }
        // 登录成功跳回 /usage 后，慢静态资源可能延缓 didFinish；按短周期轮询 Cookie 即可立即保存并销毁窗口。
        usageCookiePollTask = Task { @MainActor [weak self] in
            defer { self?.usageCookiePollTask = nil }
            for _ in 0 ..< 60 {
                guard let self,
                      !Task.isCancelled,
                      !hasFinished,
                      GeminiWebLoginCoordinator.isLoggedInUsageURL(webView?.url)
                else {
                    return
                }
                scheduleNavigationInspection()
                do {
                    try await Task.sleep(for: .milliseconds(350))
                } catch {
                    return
                }
            }
        }
    }
}

extension GeminiWebLoginWindowController: NSWindowDelegate {
    func windowWillClose(_: Notification) {
        guard !hasFinished else {
            return
        }
        Self.logger.info("用户关闭 Gemini 登录窗口，取消本次登录并释放 WebView")
        cancelActiveAttemptIfNeeded()
        finishAndTeardown(outcome: .cancelled, closeWindow: false)
    }
}

extension GeminiWebLoginWindowController: WKNavigationDelegate {
    func webView(
        _: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        if GeminiWebLoginCoordinator.isAllowedInteractiveNavigationURL(
            navigationAction.request.url,
            isMainFrame: isMainFrame
        ) {
            decisionHandler(.allow)
        } else {
            Self.logger.warning("已拦截非白名单的 Gemini 登录导航请求")
            decisionHandler(.cancel)
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation _: WKNavigation?) {
        guard !hasFinished else {
            return
        }
        let message = GeminiWebLoginCoordinator.isLoggedInUsageURL(webView.url)
            ? String(localized: "正在完成登录并同步额度…")
            : String(localized: "正在加载 Google 登录页…")
        statusBar?.showLoading(message: message, progress: max(webView.estimatedProgress, 0.1))
    }

    func webView(_ webView: WKWebView, didCommit _: WKNavigation?) {
        handleURLChange(webView.url)
    }

    func webView(_ webView: WKWebView, didFinish _: WKNavigation?) {
        if GeminiWebLoginCoordinator.isLoggedInUsageURL(webView.url) {
            scheduleNavigationInspection()
            startUsageCookiePollingIfNeeded()
        } else {
            statusBar?.hideStatus()
        }
    }

    func webView(_: WKWebView, didFailProvisionalNavigation _: WKNavigation?, withError error: any Error) {
        handleNavigationError(error)
    }

    func webView(_: WKWebView, didFail _: WKNavigation?, withError error: any Error) {
        handleNavigationError(error)
    }

    private func handleNavigationError(_ error: any Error) {
        guard !hasFinished, !GeminiWebLoginCoordinator.shouldIgnoreNavigationError(error) else {
            return
        }
        Self.logger.warning("Gemini 登录页面加载失败：\(error.localizedDescription, privacy: .public)")
        statusBar?.showError(String(localized: "页面加载失败：\(error.localizedDescription)"))
    }
}

extension GeminiWebLoginWindowController: WKUIDelegate {
    func webView(
        _ webView: WKWebView,
        createWebViewWith _: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures _: WKWindowFeatures
    ) -> WKWebView? {
        guard navigationAction.targetFrame == nil else {
            return nil
        }
        let isAllowed = GeminiWebLoginCoordinator.isAllowedInteractiveNavigationURL(
            navigationAction.request.url,
            isMainFrame: true
        )
        if isAllowed {
            webView.load(navigationAction.request)
        } else {
            Self.logger.warning("已拦截非白名单的 Gemini 登录弹窗请求")
        }
        return nil
    }
}

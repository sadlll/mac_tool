import AppKit
import Foundation
import MacToolCore
import os
import WebKit

/// 按需创建的原生 `WKWebView` 登录窗口控制器（登录完成或窗口关闭后立即彻底销毁）。
///
/// 遵循 ADR 0007 与低资源占用约束：
/// - 仅在用户点击「登录 Gemini…」时才实例化，平时不驻留任何 `WKWebView` 或 WebKit 进程；
/// - 使用 `.nonPersistent()` 数据存储，不向 WebKit 磁盘目录落盘 Cookie 或缓存；
/// - 登录完成或用户关闭窗口后立即解除代理、移除视图、清空临时数据存储并置空全部引用。
@MainActor
final class GeminiWebLoginWindowController: NSObject {
    private static let logger = Logger(subsystem: "com.sadlll.mac-tool", category: "GeminiWebLogin")

    private let coordinator: GeminiWebLoginCoordinator
    private var onFinish: ((GeminiWebLoginOutcome) -> Void)?

    private var window: NSWindow?
    private var webView: WKWebView?
    private var websiteDataStore: WKWebsiteDataStore?
    private var urlObservation: NSKeyValueObservation?
    private var inspectionTask: Task<Void, Never>?
    private var needsReinspection = false
    private var hasFinished = false

    init(
        coordinator: GeminiWebLoginCoordinator,
        onFinish: @escaping (GeminiWebLoginOutcome) -> Void
    ) {
        self.coordinator = coordinator
        self.onFinish = onFinish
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
            finishAndTeardown(outcome: .failed("Gemini 登录地址配置无效"), closeWindow: false)
            return
        }

        let dataStore = WKWebsiteDataStore.nonPersistent()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true

        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 960, height: 720), configuration: configuration)
        webView.customUserAgent = GeminiWebLoginCoordinator.browserUserAgent
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.autoresizingMask = [.width, .height]

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = String(localized: "登录 Gemini")
        window.minSize = NSSize(width: 640, height: 520)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = webView
        window.center()

        websiteDataStore = dataStore
        self.webView = webView
        self.window = window

        urlObservation = webView.observe(\.url, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.scheduleNavigationInspection()
            }
        }

        Self.logger.info("按需打开 Gemini 原生网页登录窗口")
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)

        Task { @MainActor [weak self, coordinator] in
            await coordinator.beginLogin()
            guard let self, !self.hasFinished else {
                return
            }
            self.webView?.load(URLRequest(url: loginURL))
        }
    }

    /// 主动取消并销毁登录窗口（例如用户点击退出登录时调用）。
    func cancelAndClose() {
        guard !hasFinished else {
            return
        }
        Task { [coordinator] in
            await coordinator.cancelLogin()
        }
        finishAndTeardown(outcome: .cancelled, closeWindow: true)
    }

    private func scheduleNavigationInspection() {
        guard !hasFinished,
              let currentURL = webView?.url,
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

            let cookies = await dataStore.httpCookieStore.allCookies()
            guard !Task.isCancelled, !hasFinished else {
                return
            }

            do {
                let evaluation = try await coordinator.evaluateNavigation(
                    url: currentURL,
                    cookies: cookies
                )
                guard !hasFinished else {
                    return
                }
                if evaluation == .completed {
                    Self.logger.info("Gemini 网页登录完成，立即关闭并销毁 WebView")
                    finishAndTeardown(outcome: .completed, closeWindow: true)
                }
            } catch {
                guard !hasFinished else {
                    return
                }
                Self.logger.error("保存 Gemini 网页会话失败：\(error.localizedDescription, privacy: .private)")
                finishAndTeardown(outcome: .failed(error.localizedDescription), closeWindow: true)
            }
        }
    }

    private func finishAndTeardown(outcome: GeminiWebLoginOutcome, closeWindow: Bool) {
        guard !hasFinished else {
            return
        }
        hasFinished = true

        urlObservation?.invalidate()
        urlObservation = nil
        inspectionTask?.cancel()
        inspectionTask = nil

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

extension GeminiWebLoginWindowController: NSWindowDelegate {
    func windowWillClose(_: Notification) {
        guard !hasFinished else {
            return
        }
        Self.logger.info("用户关闭 Gemini 登录窗口，取消本次登录并释放 WebView")
        Task { [coordinator] in
            await coordinator.cancelLogin()
        }
        finishAndTeardown(outcome: .cancelled, closeWindow: false)
    }
}

extension GeminiWebLoginWindowController: WKNavigationDelegate {
    func webView(_: WKWebView, didCommit _: WKNavigation?) {
        scheduleNavigationInspection()
    }

    func webView(_: WKWebView, didFinish _: WKNavigation?) {
        scheduleNavigationInspection()
    }
}

extension GeminiWebLoginWindowController: WKUIDelegate {
    func webView(
        _ webView: WKWebView,
        createWebViewWith _: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures _: WKWindowFeatures
    ) -> WKWebView? {
        if navigationAction.targetFrame == nil {
            webView.load(navigationAction.request)
        }
        return nil
    }
}

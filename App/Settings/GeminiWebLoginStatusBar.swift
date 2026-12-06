import AppKit
import Foundation
import MacToolCore
import WebKit

/// Gemini 原生网页登录窗口顶部的轻量加载进度与错误重试栏。
@MainActor
final class GeminiWebLoginStatusBar: NSView {
    private let progressBar: NSProgressIndicator
    private let bannerContainer: NSStackView
    private let messageLabel: NSTextField
    private let retryButton: NSButton
    private var onRetry: (() -> Void)?

    init(onRetry: @escaping () -> Void) {
        self.onRetry = onRetry

        progressBar = NSProgressIndicator()
        progressBar.style = .bar
        progressBar.isIndeterminate = false
        progressBar.minValue = 0
        progressBar.maxValue = 1
        progressBar.doubleValue = 0
        progressBar.controlSize = .small
        progressBar.translatesAutoresizingMaskIntoConstraints = false

        messageLabel = NSTextField(labelWithString: "")
        messageLabel.font = .systemFont(ofSize: 12)
        messageLabel.lineBreakMode = .byTruncatingTail
        messageLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        retryButton = NSButton(title: String(localized: "重试"), target: nil, action: nil)
        retryButton.bezelStyle = .rounded
        retryButton.controlSize = .small
        retryButton.isHidden = true

        bannerContainer = NSStackView(views: [messageLabel, retryButton])
        bannerContainer.orientation = .horizontal
        bannerContainer.alignment = .centerY
        bannerContainer.spacing = 8
        bannerContainer.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 12)
        bannerContainer.translatesAutoresizingMaskIntoConstraints = false

        super.init(frame: .zero)

        retryButton.target = self
        retryButton.action = #selector(handleRetryTapped)

        let verticalStack = NSStackView(views: [bannerContainer, progressBar])
        verticalStack.orientation = .vertical
        verticalStack.alignment = .leading
        verticalStack.spacing = 0
        verticalStack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(verticalStack)
        NSLayoutConstraint.activate([
            verticalStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            verticalStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            verticalStack.topAnchor.constraint(equalTo: topAnchor),
            verticalStack.bottomAnchor.constraint(equalTo: bottomAnchor),
            bannerContainer.leadingAnchor.constraint(equalTo: verticalStack.leadingAnchor),
            bannerContainer.trailingAnchor.constraint(equalTo: verticalStack.trailingAnchor),
            progressBar.leadingAnchor.constraint(equalTo: verticalStack.leadingAnchor),
            progressBar.trailingAnchor.constraint(equalTo: verticalStack.trailingAnchor),
            progressBar.heightAnchor.constraint(equalToConstant: 3),
        ])
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    func showLoading(message: String, progress: Double) {
        messageLabel.stringValue = message
        messageLabel.textColor = .secondaryLabelColor
        retryButton.isHidden = true
        bannerContainer.isHidden = false
        progressBar.doubleValue = min(max(progress, 0.05), 1.0)
        progressBar.isHidden = false
        isHidden = false
    }

    func updateProgress(_ progress: Double) {
        guard retryButton.isHidden else {
            return
        }
        progressBar.doubleValue = min(max(progress, 0.05), 1.0)
        if progress >= 1.0 {
            progressBar.isHidden = true
        }
    }

    func hideStatus() {
        retryButton.isHidden = true
        progressBar.isHidden = true
        bannerContainer.isHidden = true
        isHidden = true
    }

    func showError(_ message: String) {
        messageLabel.stringValue = message
        messageLabel.textColor = .systemRed
        retryButton.isHidden = false
        bannerContainer.isHidden = false
        progressBar.isHidden = true
        isHidden = false
    }

    func teardown() {
        onRetry = nil
        retryButton.target = nil
    }

    @objc
    private func handleRetryTapped() {
        onRetry?()
    }

    /// 组合状态栏与 `WKWebView` 的纵向容器视图。
    func wrapWebView(_ webView: NSView) -> NSView {
        translatesAutoresizingMaskIntoConstraints = false
        webView.translatesAutoresizingMaskIntoConstraints = false

        let container = NSStackView(views: [self, webView])
        container.orientation = .vertical
        container.alignment = .leading
        container.spacing = 0
        NSLayoutConstraint.activate([
            leadingAnchor.constraint(equalTo: container.leadingAnchor),
            trailingAnchor.constraint(equalTo: container.trailingAnchor),
            webView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])
        return container
    }

    /// 创建无落盘 `.nonPersistent()` 登录用 `WKWebView`。
    static func makeLoginWebView(
        dataStore: WKWebsiteDataStore,
        navigationDelegate: any WKNavigationDelegate,
        uiDelegate: any WKUIDelegate
    ) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true

        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 960, height: 720), configuration: configuration)
        webView.customUserAgent = GeminiWebSessionDefaults.browserUserAgent
        webView.navigationDelegate = navigationDelegate
        webView.uiDelegate = uiDelegate
        webView.autoresizingMask = [.width, .height]
        return webView
    }

    /// 创建独立原生登录窗口。
    static func makeLoginWindow(contentView: NSView, delegate: any NSWindowDelegate) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = String(localized: "登录 Gemini")
        window.minSize = NSSize(width: 640, height: 520)
        window.isReleasedWhenClosed = false
        window.delegate = delegate
        window.contentView = contentView
        window.center()
        return window
    }
}

import Foundation
import MacToolCore
import XCTest

final class GeminiWebLoginAllowlistTests: XCTestCase {
    func testIsAllowedMainFrameHostAllowsOnlyTrustedGoogleAuthHosts() {
        let allowedHosts = [
            "gemini.google.com",
            "accounts.google.com",
            "accounts.google.co.jp",
            "accounts.google.com.hk",
            "accounts.google.de",
            "accounts.youtube.com",
            "gds.google.com",
            "consent.google.com",
            "myaccount.google.com",
            "ogs.google.com",
        ]
        for host in allowedHosts {
            XCTAssertTrue(
                GeminiWebLoginCoordinator.isAllowedMainFrameHost(host),
                "应放行主框架认证域名：\(host)"
            )
        }

        let rejectedHosts = [
            "",
            "evil.example",
            "accounts.google.evil.com",
            "evil.accounts.google.com",
            "evilgoogle.com",
            "www.google.com",
        ]
        for host in rejectedHosts {
            XCTAssertFalse(
                GeminiWebLoginCoordinator.isAllowedMainFrameHost(host),
                "应拦截非白名单主框架域名：\(host)"
            )
        }
    }

    func testIsAllowedInteractiveNavigationURLValidatesMainFrameSchemesAndDomains() {
        let allowedMainFrameURLs = [
            "https://gemini.google.com/usage",
            "https://accounts.google.com/v3/signin/identifier",
            "https://accounts.google.co.jp/v3/signin/identifier",
            "https://accounts.youtube.com/accounts/SetSID",
            "https://gds.google.com/web/chip",
            "https://consent.google.com/m",
            "https://myaccount.google.com/security",
            "https://ogs.google.com/widget/app",
            "https://www.google.com/accounts/SetOSID",
            "about:blank",
        ]
        for raw in allowedMainFrameURLs {
            XCTAssertTrue(
                GeminiWebLoginCoordinator.isAllowedInteractiveNavigationURL(URL(string: raw), isMainFrame: true),
                "应放行交互式主框架 URL：\(raw)"
            )
        }

        let rejectedMainFrameURLs = [
            "http://gemini.google.com/usage",
            "http://accounts.google.com/v3/signin",
            "file:///etc/passwd",
            "javascript:alert(1)",
            "data:text/html,<script>alert(1)</script>",
            "https://evil.example/phish",
            "https://accounts.google.evil.com/signin",
            "https://www.google.com/search?q=gemini",
        ]
        XCTAssertFalse(GeminiWebLoginCoordinator.isAllowedInteractiveNavigationURL(nil, isMainFrame: true))
        for raw in rejectedMainFrameURLs {
            XCTAssertFalse(
                GeminiWebLoginCoordinator.isAllowedInteractiveNavigationURL(URL(string: raw), isMainFrame: true),
                "应拦截主框架 URL：\(raw)"
            )
        }
    }

    func testIsAllowedInteractiveNavigationURLValidatesSubframeDomains() {
        let allowedSubframeURLs = [
            "https://www.gstatic.com/recaptcha/api2/anchor",
            "https://lh3.googleusercontent.com/a/avatar",
            "https://apis.google.com/js/api.js",
            "https://www.google.com/recaptcha/api2/bframe",
            "https://accounts.youtube.com/RotateCookiesPage",
            "about:blank",
        ]
        for raw in allowedSubframeURLs {
            XCTAssertTrue(
                GeminiWebLoginCoordinator.isAllowedInteractiveNavigationURL(URL(string: raw), isMainFrame: false),
                "应放行登录子框架 URL：\(raw)"
            )
        }

        let rejectedSubframeURLs = [
            "http://www.gstatic.com/script.js",
            "https://evil.example/frame",
            "https://notgstatic.com/frame",
            "javascript:void(0)",
            "file:///tmp/test.html",
        ]
        for raw in rejectedSubframeURLs {
            XCTAssertFalse(
                GeminiWebLoginCoordinator.isAllowedInteractiveNavigationURL(URL(string: raw), isMainFrame: false),
                "应拦截非白名单子框架 URL：\(raw)"
            )
        }
    }
}

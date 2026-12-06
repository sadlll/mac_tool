import Foundation
import MacToolCore
import XCTest

final class GeminiUsageParserTests: XCTestCase {
    func testUsageParserParsesSSRPreloadFixture() throws {
        let htmlData = try loadFixture("gemini_usage_ssr_valid.html")
        let fetchedAt = Date(timeIntervalSince1970: 1_796_560_000)

        let snapshot = try GeminiUsageParser().parse(data: htmlData, fetchedAt: fetchedAt)

        XCTAssertEqual(snapshot.provider, .gemini)
        XCTAssertEqual(snapshot.fetchedAt, fetchedAt)
        XCTAssertEqual(snapshot.planName, "Pro")
        XCTAssertEqual(snapshot.primaryWindow?.id, "session_5h")
        XCTAssertEqual(snapshot.primaryWindow?.label, "5 小时会话")
        XCTAssertEqual(try XCTUnwrap(snapshot.primaryWindow?.usedPercentage), 0.0, accuracy: 0.0001)
        XCTAssertEqual(
            snapshot.primaryWindow?.resetAt,
            try Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse("2026-12-06T15:38:02.756727Z")
        )
        XCTAssertEqual(snapshot.secondaryWindow?.id, "weekly")
        XCTAssertEqual(snapshot.secondaryWindow?.label, "周额度")
        XCTAssertEqual(try XCTUnwrap(snapshot.secondaryWindow?.usedPercentage), 0.320003, accuracy: 0.000001)
        XCTAssertEqual(
            snapshot.secondaryWindow?.resetAt,
            try Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse("2026-12-09T12:38:02.756779Z")
        )
        XCTAssertNil(snapshot.billingSummary)
        XCTAssertTrue(snapshot.modelQuotas.isEmpty)
    }

    func testUsageParserParsesDirectGraphQLWithOverageCreditsAndTierMapping() throws {
        let jsonData = try loadFixture("gemini_usage_graphql_overage.json")
        let fetchedAt = Date(timeIntervalSince1970: 1_796_560_000)

        let snapshot = try GeminiUsageParser().parse(data: jsonData, fetchedAt: fetchedAt)

        XCTAssertEqual(snapshot.provider, .gemini)
        XCTAssertEqual(snapshot.planName, "Ultra")
        XCTAssertEqual(try XCTUnwrap(snapshot.primaryWindow?.usedPercentage), 42.5, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(snapshot.secondaryWindow?.usedPercentage), 18.0, accuracy: 0.0001)
        XCTAssertEqual(snapshot.billingSummary, "额外 AI Credits 剩余 1250")

        let tierCases: [(String, String)] = [
            ("TIER1", "Pro"),
            ("TIER2", "Ultra"),
            ("TIER_HELIUM", "Plus"),
            ("PLUS", "Plus"),
            ("FREE", "Free"),
            ("TIER0", "Free"),
        ]
        for (rawTier, expectedPlan) in tierCases {
            let payload = """
            {"data":{"viewer":{"if_can_see_usage_limits":{"rpcs":{"getUsageInfo":{
              "subscriptionTier":"\(rawTier)",
              "pools":[{"poolType":"GXU_FIVE_HOURLY","percentageUsed":0.5}]
            }}}}}}
            """
            let parsed = try GeminiUsageParser().parse(data: Data(payload.utf8), fetchedAt: fetchedAt)
            XCTAssertEqual(parsed.planName, expectedPlan, "档位 \(rawTier) 映射不正确")
        }
    }

    func testUsageParserClampsOverflowAndRejectsNegativeOrDisabledOrMalformedPayloads() throws {
        let fetchedAt = Date(timeIntervalSince1970: 1_796_560_000)

        let overflowJSON = """
        {"data":{"viewer":{"if_can_see_usage_limits":{"rpcs":{"getUsageInfo":{
          "subscriptionTier":"TIER1",
          "pools":[{"poolType":"GXU_FIVE_HOURLY","percentageUsed":1.25}]
        }}}}}}
        """
        let clampedSnapshot = try GeminiUsageParser().parse(data: Data(overflowJSON.utf8), fetchedAt: fetchedAt)
        XCTAssertEqual(clampedSnapshot.primaryWindow?.usedPercentage, 100)

        let negativeJSON = """
        {"data":{"viewer":{"if_can_see_usage_limits":{"rpcs":{"getUsageInfo":{
          "subscriptionTier":"TIER1",
          "pools":[{"poolType":"GXU_FIVE_HOURLY","percentageUsed":-0.05}]
        }}}}}}
        """
        assertThrowsUnsupportedFormat(Data(negativeJSON.utf8), fetchedAt: fetchedAt)
        try assertThrowsUnsupportedFormat(loadFixture("gemini_usage_disabled.html"), fetchedAt: fetchedAt)
        assertThrowsUnsupportedFormat(
            Data("<html><body><div>no preload script</div></body></html>".utf8),
            fetchedAt: fetchedAt
        )

        let signInHTML = Data(
            """
            <html><head>
            <meta http-equiv="refresh" content="0;url=https://accounts.google.com/ServiceLogin">
            </head></html>
            """.utf8
        )
        XCTAssertThrowsError(try GeminiUsageParser().parse(data: signInHTML, fetchedAt: fetchedAt)) { err in
            XCTAssertEqual(err as? ProviderError, .unauthorized)
        }
    }

    func testUsageParserDistinguishesSignInPageFromLoggedInFormatChangeWithAccountLinks() {
        let fetchedAt = Date(timeIntervalSince1970: 1_796_560_000)

        let googleSignInFormHTML = Data(
            """
            <!doctype html>
            <html>
            <head><title>Sign in - Google Accounts</title></head>
            <body>
            <script>window.WIZ_global_data = {"nQyAE":{}};</script>
            <form action="https://accounts.google.com/v3/signin/identifier" method="post">
              <input id="identifierId" name="identifier" type="email">
            </form>
            </body>
            </html>
            """.utf8
        )
        XCTAssertThrowsError(try GeminiUsageParser().parse(data: googleSignInFormHTML, fetchedAt: fetchedAt)) { err in
            XCTAssertEqual(err as? ProviderError, .unauthorized)
        }

        let loggedInBardShellChangedPreloadHTML = Data(
            """
            <!doctype html>
            <html>
            <head><script src="/_/BardChatUi/static/app.js"></script></head>
            <body>
              <a href="https://accounts.google.com/SignOutOptions?hl=zh-CN">退出</a>
              <a href="https://accounts.google.com/AccountChooser?continue=https://gemini.google.com/usage">切换账号</a>
              <script type="application/json" data-bg3-relay-preload>
                {"events":[{"chunk":"{\\"data\\":{\\"v2\\":true}}"}]}
              </script>
            </body>
            </html>
            """.utf8
        )
        assertThrowsUnsupportedFormat(loggedInBardShellChangedPreloadHTML, fetchedAt: fetchedAt)

        let loggedInWizPageWithAccountSwitcherHTML = Data(
            """
            <!doctype html>
            <html>
            <head><title>Gemini</title></head>
            <body>
              <script>window.WIZ_global_data = {"cfb2h":"gemini.usage"};</script>
              <a href="https://accounts.google.com/SignOutOptions?hl=zh-CN">Sign out</a>
              <a href="https://accounts.google.com/AccountChooser?continue=https://gemini.google.com/usage">Switch</a>
              <main><div>Usage format changed</div></main>
            </body>
            </html>
            """.utf8
        )
        assertThrowsUnsupportedFormat(loggedInWizPageWithAccountSwitcherHTML, fetchedAt: fetchedAt)
    }

    private func assertThrowsUnsupportedFormat(_ data: Data, fetchedAt: Date) {
        XCTAssertThrowsError(try GeminiUsageParser().parse(data: data, fetchedAt: fetchedAt)) { err in
            if case .unsupportedFormat = err as? ProviderError {
                // expected
            } else {
                XCTFail("期望抛出 unsupportedFormat，实际：\(err)")
            }
        }
    }

    private func loadFixture(_ filename: String) throws -> Data {
        let url = try XCTUnwrap(
            Bundle.module.url(forResource: filename, withExtension: nil, subdirectory: "Fixtures")
        )
        return try Data(contentsOf: url)
    }
}

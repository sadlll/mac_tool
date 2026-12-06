import Foundation
import MacToolCore
import XCTest

final class GeminiSessionPresentationTests: XCTestCase {
    func testGeminiSessionPresentationMapsMissingExpiredAndInvalidStates() {
        let missing = GeminiSessionPresentation(
            runtimeState: ProviderRuntimeState(provider: .gemini, credentialStatus: .missing)
        )
        XCTAssertEqual(missing.menuBarState, .unauthenticated)
        XCTAssertEqual(missing.settingsStatus, .unauthenticated)
        XCTAssertTrue(missing.showsLoginGuidance)
        XCTAssertFalse(missing.canSignOut)

        let expired = GeminiSessionPresentation(
            runtimeState: ProviderRuntimeState(
                provider: .gemini,
                credentialStatus: .available(source: "mac_tool 钥匙串"),
                lastError: .unauthorized,
                lastErrorMessage: ProviderError.unauthorized.localizedDescription
            )
        )
        XCTAssertEqual(expired.menuBarState, .expired)
        XCTAssertEqual(expired.settingsStatus, .expired)
        XCTAssertTrue(expired.showsLoginGuidance)
        XCTAssertTrue(expired.canSignOut)

        let invalid = GeminiSessionPresentation(
            runtimeState: ProviderRuntimeState(
                provider: .gemini,
                credentialStatus: .invalid(reason: "格式错误")
            )
        )
        XCTAssertEqual(invalid.menuBarState, .invalidSession)
        XCTAssertEqual(invalid.settingsStatus, .invalid(reason: "格式错误"))
        XCTAssertTrue(invalid.showsLoginGuidance)
        XCTAssertTrue(invalid.canSignOut)
    }

    func testGeminiSessionPresentationMapsHealthyErrorAndUnloadedStates() {
        let networkIssue = GeminiSessionPresentation(
            runtimeState: ProviderRuntimeState(
                provider: .gemini,
                credentialStatus: .available(source: "mac_tool 钥匙串"),
                lastError: .networkFailure("超时"),
                lastErrorMessage: "网络请求失败：超时"
            )
        )
        XCTAssertEqual(networkIssue.menuBarState, .error("网络请求失败：超时"))
        XCTAssertEqual(networkIssue.settingsStatus, .signedIn(source: "mac_tool 钥匙串"))
        XCTAssertFalse(networkIssue.showsLoginGuidance)
        XCTAssertTrue(networkIssue.canSignOut)

        let healthy = GeminiSessionPresentation(
            runtimeState: ProviderRuntimeState(
                provider: .gemini,
                credentialStatus: .available(source: "mac_tool 钥匙串")
            )
        )
        XCTAssertEqual(healthy.menuBarState, .healthy)
        XCTAssertEqual(healthy.settingsStatus, .signedIn(source: "mac_tool 钥匙串"))
        XCTAssertFalse(healthy.showsLoginGuidance)
        XCTAssertTrue(healthy.canSignOut)

        let unloaded = GeminiSessionPresentation(runtimeState: nil)
        XCTAssertEqual(unloaded.menuBarState, .healthy)
        XCTAssertEqual(unloaded.settingsStatus, .undetected)
        XCTAssertFalse(unloaded.showsLoginGuidance)
        XCTAssertFalse(unloaded.canSignOut)
    }
}

import MacToolCore
import SwiftUI

/// 设置页「账户关联」中的 Gemini 自管会话管理区域（手动导入 Cookie 与退出登录）。
struct GeminiSessionSettingsSection: View {
    @Bindable var model: AppModel

    @State private var cookieInput = ""
    @State private var feedbackMessage: String?
    @State private var feedbackIsError = false
    @State private var isUpdating = false

    var body: some View {
        GroupBox("Gemini 会话管理") {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    SecureField("粘贴 gemini.google.com 的 Cookie 字符串…", text: $cookieInput)
                        .textFieldStyle(.roundedBorder)
                        .disabled(isUpdating)

                    Button("导入 Cookie") {
                        Task {
                            await handleImportCookie()
                        }
                    }
                    .disabled(
                        isUpdating || cookieInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )

                    if canSignOut {
                        Button("退出登录", role: .destructive) {
                            Task {
                                await handleSignOut()
                            }
                        }
                        .disabled(isUpdating)
                    }
                }

                if let feedback = feedbackMessage {
                    Text(feedback)
                        .font(.caption)
                        .foregroundStyle(feedbackIsError ? .orange : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("支持完整 Cookie: 请求头或 name=value; ... 文本；仅存于 mac_tool 自管钥匙串中。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.top, 2)
        }
    }

    private var canSignOut: Bool {
        guard let status = model.schedulerState.providers[.gemini]?.credentialStatus else {
            return false
        }
        switch status {
        case .available, .invalid:
            return true
        case .missing:
            return false
        }
    }

    private func handleImportCookie() async {
        isUpdating = true
        defer { isUpdating = false }
        let input = cookieInput
        do {
            try await model.importGeminiCookie(input)
            cookieInput = ""
            let runtime = model.schedulerState.providers[.gemini]
            if runtime?.lastError == .unauthorized {
                feedbackIsError = true
                feedbackMessage = "Cookie 已保存，但当前会话已过期，请重新复制最新 Cookie。"
            } else if let errorMessage = runtime?.lastErrorMessage {
                feedbackIsError = true
                feedbackMessage = "Cookie 已保存，但刷新失败：\(errorMessage)"
            } else {
                feedbackIsError = false
                feedbackMessage = "已保存 Gemini 会话并完成同步。"
            }
        } catch {
            feedbackIsError = true
            feedbackMessage = error.localizedDescription
        }
    }

    private func handleSignOut() async {
        isUpdating = true
        defer { isUpdating = false }
        do {
            try await model.signOutGemini()
            cookieInput = ""
            feedbackIsError = false
            feedbackMessage = "已退出 Gemini 登录并清除本地会话。"
        } catch {
            feedbackIsError = true
            feedbackMessage = error.localizedDescription
        }
    }
}

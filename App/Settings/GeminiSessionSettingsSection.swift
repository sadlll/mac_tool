import MacToolCore
import SwiftUI

/// 设置页「账户关联」中的 Gemini 自管会话管理区域（按需网页登录、退出登录与折叠的手动导入兜底）。
struct GeminiSessionSettingsSection: View {
    @Bindable var model: AppModel

    @State private var cookieInput = ""
    @State private var isManualImportExpanded = false
    @State private var feedbackMessage: String?
    @State private var feedbackIsError = false
    @State private var isUpdating = false
    @State private var feedbackToken: UInt64 = 0

    var body: some View {
        GroupBox("Gemini 会话管理") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Button("登录 Gemini…") {
                        handleWebLogin()
                    }
                    .disabled(isUpdating)

                    if presentation.canSignOut {
                        Button("退出登录", role: .destructive) {
                            Task {
                                await handleSignOut()
                            }
                        }
                        .disabled(isUpdating)
                    }

                    if model.isGeminiWebLoginActive {
                        ProgressView()
                            .controlSize(.small)
                        Text("正在等待网页登录…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 0)
                }

                if let feedback = feedbackMessage {
                    Text(feedback)
                        .font(.caption)
                        .foregroundStyle(feedbackIsError ? .orange : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("通过原生网页窗口完成 Google 登录，成功后立即销毁窗口；会话仅保存于 mac_tool 自管钥匙串。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                DisclosureGroup("高级：手动导入 Cookie", isExpanded: $isManualImportExpanded) {
                    VStack(alignment: .leading, spacing: 6) {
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
                                isUpdating
                                    || cookieInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            )
                        }

                        Text("支持完整 Cookie: 请求头或 name=value; ... 文本；仅存于 mac_tool 自管钥匙串中。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, 4)
                }
                .font(.caption)
            }
            .padding(.top, 2)
        }
    }

    private var presentation: GeminiSessionPresentation {
        GeminiSessionPresentation(runtimeState: model.schedulerState.providers[.gemini])
    }

    private func handleWebLogin() {
        if model.isGeminiWebLoginActive {
            model.presentGeminiWebLogin(onOutcome: { _ in })
            return
        }
        feedbackToken &+= 1
        let expectedToken = feedbackToken
        feedbackIsError = false
        feedbackMessage = nil
        let hadExistingSession = presentation.canSignOut
        model.presentGeminiWebLogin(
            onOutcome: { outcome in
                guard feedbackToken == expectedToken else {
                    return
                }
                switch outcome {
                case .completed:
                    feedbackIsError = false
                    feedbackMessage = String(localized: "已完成 Gemini 登录，正在同步额度…")
                case .cancelled:
                    feedbackIsError = false
                    feedbackMessage = hadExistingSession
                        ? String(localized: "已取消本次登录，原有会话保持不变。")
                        : String(localized: "已取消 Gemini 登录。")
                case let .failed(reason):
                    feedbackIsError = true
                    feedbackMessage = String(localized: "登录失败：\(reason)")
                }
            },
            onRefreshCompleted: {
                guard feedbackToken == expectedToken else {
                    return
                }
                applyPostSaveFeedback(successMessage: String(localized: "已完成 Gemini 登录并同步额度。"))
            }
        )
    }

    private func handleImportCookie() async {
        feedbackToken &+= 1
        isUpdating = true
        defer { isUpdating = false }
        let input = cookieInput
        do {
            try await model.importGeminiCookie(input)
            cookieInput = ""
            applyPostSaveFeedback(successMessage: String(localized: "已保存 Gemini 会话并完成同步。"))
        } catch {
            feedbackIsError = true
            feedbackMessage = error.localizedDescription
        }
    }

    private func handleSignOut() async {
        feedbackToken &+= 1
        isUpdating = true
        defer { isUpdating = false }
        do {
            try await model.signOutGemini()
            cookieInput = ""
            feedbackIsError = false
            feedbackMessage = String(localized: "已退出 Gemini 登录并清除本地会话。")
        } catch {
            feedbackIsError = true
            feedbackMessage = error.localizedDescription
        }
    }

    private func applyPostSaveFeedback(successMessage: String) {
        let runtime = model.schedulerState.providers[.gemini]
        if runtime?.lastError == .unauthorized {
            feedbackIsError = true
            feedbackMessage = String(localized: "会话已保存，但当前登录已过期，请重新登录。")
        } else if let errorMessage = runtime?.lastErrorMessage {
            feedbackIsError = true
            feedbackMessage = String(localized: "会话已保存，但刷新失败：\(errorMessage)")
        } else {
            feedbackIsError = false
            feedbackMessage = successMessage
        }
    }
}

import SwiftUI

struct MorningRequestSection: View {
    var body: some View {
        Section("每天 07:00 发送模型消息") {
            MorningToggle(service: .codex, title: "Codex")
            MorningToggle(service: .agy, title: "Antigravity（agy 当前模型）")
            Text("通过已登录的命令行工具各发一条短消息，可能消耗额度或产生费用。系统睡眠时跳过，重置时间由服务决定。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

private struct MorningToggle: View {
    let service: MorningRequest
    let title: LocalizedStringKey
    @AppStorage private var enabled: Bool
    @AppStorage private var result: Double

    init(service: MorningRequest, title: LocalizedStringKey) {
        self.service = service
        self.title = title
        _enabled = AppStorage(wrappedValue: false, service.enabledKey)
        _result = AppStorage(wrappedValue: 0, service.resultKey)
    }

    var body: some View {
        Toggle(isOn: $enabled) {
            VStack(alignment: .leading) {
                Text(title)
                if service.executable == nil {
                    Text("未找到命令行工具").font(.caption).foregroundStyle(.secondary)
                } else if result != 0 {
                    HStack {
                        Text(result > 0 ? "上次运行成功" : "上次运行失败")
                        Text(Date(timeIntervalSince1970: abs(result)), format: .dateTime.month().day().hour().minute())
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        }
    }
}

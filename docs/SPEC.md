# mac_tool 产品与技术规格说明书（SPEC）

> 本文档是 `mac_tool` 的唯一需求与契约事实来源（Single Source of Truth）。架构选型原因见 `docs/adr/`，任务拆解见 [docs/PLAN.md](./PLAN.md)。

## 1. 目标与范围

### 1.1 目标
提供一个轻量、低资源占用的 macOS 菜单栏常驻应用与桌面小组件集合，实时监控用户在 **Codex、Antigravity（AGY）、Cursor、Gemini** 四个 AI 服务上的订阅额度使用情况。

### 1.2 非目标（Out of Scope）
- **不支持其他 AI 服务**（仅支持上述 4 家，不接受新增第 5 个服务的 PR）
- **Codex、Antigravity、Cursor 不自建账号系统或内嵌登录 WebView**，继续严格遵守 ADR 0001 只读复用本机已有登录态；仅为 **Gemini** 按 [ADR 0007](./adr/0007-gemini-web-session-and-provider-scope.md) 设立网页会话局部例外（自管 Keychain 存储会话 Cookie，支持手动导入 Cookie 与按需登录）
- **不做多合一总览小组件**，每家服务各自提供独立桌面小组件
- **不上架 Mac App Store**（主应用不开沙盒以便读取本机工具凭据）
- **不收集任何遥测、统计或崩溃上报数据**
- **不设 Beta 更新通道**，仅发布稳定版

### 1.3 运行环境
- 操作系统：macOS 14.0 Sonoma 及以上（桌面小组件、SwiftUI `MenuBarExtra`、Observation、`AppIntents`）
- 架构：Apple Silicon（arm64）
- 语言：界面与文档全中文

---

## 2. 数据模型契约（`MacToolCore`）

所有跨进程共享模型均必须为 `Codable` + `Equatable` + `Sendable` 值类型，且**严禁包含任何凭据、邮箱、用户 ID 或原始响应头**。

### 2.1 `ProviderID`
```swift
public enum ProviderID: String, CaseIterable, Codable, Identifiable, Sendable {
    case codex        // 展示名："Codex"
    case antigravity  // 展示名："Antigravity"
    case cursor       // 展示名："Cursor"
    case gemini       // 展示名："Gemini"
}
```

### 2.2 `UsageSnapshot` / `QuotaWindow` / `ModelQuota`
| 类型 | 关键字段 | 约束 |
| --- | --- | --- |
| `QuotaWindow` | `id: String`, `label: String`, `usedPercentage: Double`, `resetAt: Date?`, `detail: String?` | `usedPercentage` 强制钳位在 `0...100`；`remainingPercentage = max(0, 100 - usedPercentage)` |
| `ModelQuota` | `id: String`, `modelName: String`, `remainingPercentage: Double`, `resetAt: Date?` | `remainingPercentage` 强制钳位在 `0...100`；`usedPercentage = max(0, 100 - remainingPercentage)` |
| `UsageSnapshot` | `provider: ProviderID`, `fetchedAt: Date`, `planName: String?`, `primaryWindow: QuotaWindow?`, `secondaryWindow: QuotaWindow?`, `additionalWindows: [QuotaWindow]?`, `modelQuotas: [ModelQuota]`, `billingSummary: String?` | 严格按 `provider` 隔离；`highestUsedPercentage` 取所有窗口与模型中的最大已用比例 |

### 2.3 `CredentialStatus` 与 `ProviderError`
- `CredentialStatus`：`.available(source: String)`（仅描述脱敏路径）、`.missing`、`.invalid(reason: String)`
- `ProviderError`：`.credentialMissing`、`.credentialInvalid(String)`、`.unauthorized`、`.networkFailure(String)`、`.invalidResponse(String)`、`.unsupportedFormat(String)`

### 2.4 共享缓存契约（`SnapshotStore` / `ReadOnlySnapshotReader`）
- 存储目录：`~/Library/Application Support/mac_tool/Snapshots/<provider>.json`（ISO-8601 日期、排序键、原子写入）
- 主应用可读写；沙盒化 Widget Extension 通过只读临时例外权限只读该目录，禁止访问其他任何本机路径

---

## 3. Provider 接口契约

```swift
public protocol UsageProvider: Sendable {
    var id: ProviderID { get }
    func detectCredential() async -> CredentialStatus
    func fetchUsage() async throws -> UsageSnapshot
}
```

| Provider | 凭据来源 | 请求端点（均为非官方接口） | 核心字段映射 |
| --- | --- | --- | --- |
| **Codex** | 只读 `~/.codex/auth.json`（`tokens.access_token`、`tokens.account_id`） | `GET https://chatgpt.com/backend-api/wham/usage` | `plan_type` → `planName`；`rate_limit.primary_window` → `session_5h`；`rate_limit.secondary_window` → `weekly` |
| **Cursor** | 只读 `~/Library/Application Support/Cursor/User/globalStorage/state.vscdb`（`SQLITE_OPEN_READONLY`）+ 钥匙串 `"Cursor Safe Storage"`（新版 `cursor-safe-storage:v1:`） | `POST https://api2.cursor.sh/aiserver.v1.DashboardService/GetCurrentPeriodUsage` | `planUsage.totalPercentUsed` → `monthly_total`；`planUsage.apiPercentUsed` → `monthly_api`；`billingCycleEnd` → `resetAt`；`includedSpend / limit` → `billingSummary` |
| **Antigravity** | 只读 `~/.gemini/antigravity/daemon/*.json`（`httpPort`、`csrfToken`） | 主：`POST http://127.0.0.1:<port>/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary`<br>辅/回退：`GetUserStatus` | `response.groups[].buckets[]` → `modelQuotas`（`bucketId`、`<组名> · 周/5h`、`remainingFraction * 100`、`resetTime`）；`planInfo.planName` → `planName` |
| **Gemini** | 自管 Keychain 会话（ADR 0007 局部例外，`mac_tool` 专属服务项，不读取浏览器或 `Gemini.app` 私有文件） | `GET https://gemini.google.com/usage`（SSR `data-bg3-relay-preload` 预加载块，禁止跨域名静默重定向） | `subscriptionTier` → `planName`（`TIER1`→`Pro` 等）；`GXU_FIVE_HOURLY` → `session_5h`（`percentageUsed * 100`）；`GXU_WEEKLY` → `weekly`；可选 `OVERAGE_CREDITS` → `billingSummary` |

网络约束：
- 后台轮询仅允许访问上述官方/本机回环地址（Gemini 后台轮询仅限 `gemini.google.com`）及自动更新用的 `github.com`、`objects.githubusercontent.com`
- 一律使用 `URLSessionConfiguration.ephemeral`（禁用磁盘缓存与 Cookie 持久化）

Cursor 额外通过同一域名的 `DashboardService/GetSandUsageStatus` 读取 Grok Bot 周额度。满足显示条件时，额度进入 `additionalWindows`，并使用该接口返回的重置时间。

---

## 4. 状态流转

### 4.1 调度器状态机（`UsageScheduler`）
```mermaid
stateDiagram-v2
    [*] --> Idle
    Idle --> Running: start() / 加载本地缓存并立即刷新
    Running --> Refreshing: 轮询到期 / 每日定时 / refreshNow()
    Refreshing --> Running: 逐个 Provider 更新缓存 + 触发 WidgetCenter
    Running --> DailyOnly: 熄屏或锁屏
    DailyOnly --> DailyOnly: 每日定时刷新
    DailyOnly --> Running: 亮屏且解锁 (立即刷新一次)
    Running --> Paused: 系统睡眠
    DailyOnly --> Paused: 系统睡眠
    Paused --> DailyOnly: 唤醒后仍熄屏或锁屏
    Paused --> Running: 唤醒且亮屏解锁 (立即刷新一次)
    Running --> Stopped: stop()
```

- 各 Provider 独立轮询，固定策略，无间隔设置。平时每 5 分钟刷新一次，检测到额度消耗后改为每分钟一次。每次检测到新消耗都重新计时，满 10 分钟仍无新消耗则下次间隔恢复为 5 分钟。
- 所有成功刷新（含手动、每日定时和解锁刷新）都与上一份成功快照比较。按相同 ID 比较各额度窗口或模型分桶，首次无基准、新增项、额度恢复和重置时间变化均不算消耗。加速状态仅存内存，锁屏和睡眠期间照常计时，清除服务状态时一并清除。
- 应用运行且 Mac 未进入系统睡眠时（包括熄屏或锁屏期间），另在 Mac 本地时间 07:00、12:30、18:00 尝试刷新所有具备可用凭据的 Provider。系统时间或时区变化后重算下一时点，跳过已错过的时点，启动和唤醒仍按原流程刷新。
- 07:00 可选先发模型消息，再查额度。Codex 和 Antigravity 各有独立开关，默认关闭。允许调度延迟至 07:05 前，错过不补发。每个服务每天最多尝试一次，开始前记录本地日期，重启和回拨不重发。非早间时点、启动、唤醒、手动刷新均只读。详见 [ADR 0008](adr/0008-morning-cli-request.md)。
- 调度器在内存中记录最近六个已触发的本地时点，系统时间回拨时跳过重复时点。
- 早间消息尝试后等待已有刷新结束再重新查询，其余每日定时与正在进行的全量刷新合并，若只有单个 Provider 正在刷新则等待结束再执行全量刷新。每日定时遵守各 Provider 的退避规则，并沿用每个 Provider 仅保存最新成功用量快照的缓存契约。
- 单 Provider 连续失败 `n` 次后进入指数退避：`min(30 * 2^(n-1), 1800)` 秒（上限 30 分钟）；手动「立即刷新」忽略退避立即重试

### 4.2 阈值提醒状态机（`ThresholdEvaluator`）
- 预警阈值默认 `80%`，紧急阈值默认 `95%`（可在设置页调整或关闭）
- 状态迁移：`none → warning`（触发预警通知）、`warning → critical`（触发紧急通知）、`none → critical`（触发紧急通知）；同级不重复推送；当最高使用率回落至 `< warningPercentage` 时自动复位为 `none`

---

## 5. 异常边界与安全红线

| 异常场景 | 预期行为 |
| --- | --- |
| 凭据文件/数据库缺失（或 Gemini 未登录） | `detectCredential()` 返回 `.missing`，界面平静显示“未检测到凭据”或“未登录 Gemini”，不发起网络请求、不弹钥匙串授权、不报错崩溃 |
| HTTP 401 / 403 或 Gemini 重定向至登录页 | 返回 `ProviderError.unauthorized`，提示重新登录（Gemini 提示“登录已过期，请重新登录”），保留上次快照并进入指数退避 |
| 非官方接口 JSON 结构变化 | 返回 `ProviderError.unsupportedFormat`，保留上次成功快照或显示拉取失败，禁止崩溃或展示错误数值 |
| 单个 Provider 超时或失败 | 仅该 Provider 记录失败与退避，不影响其他 Provider 刷新与缓存写入 |
| Cursor 新版加密 token 轮询 | 派生出的 16 字节 AES 密钥仅缓存在进程内存中，同一进程生命周期内最多读取一次钥匙串 |
| Antigravity 存在已退出进程的旧 daemon JSON | 按修改时间倒序依次尝试，自动跳过连接失败的旧文件并命中活跃守护进程 |
| 系统无网络 / 睡眠锁屏 | 睡眠或锁屏暂停轮询；无网络时按指数退避，禁止紧密循环重试 |

---

## 6. 桌面小组件规格

- **四个独立小组件**：`CodexQuotaWidget`、`CursorQuotaWidget`、`AntigravityQuotaWidget`、`GeminiQuotaWidget`，均支持 `systemSmall` 与 `systemMedium`
- **统一展示剩余百分比**，并在右键 →「编辑小组件」支持切换两种样式：
  - **圆环样式（默认）**：圆环进度圈、居中剩余百分比、窗口标签和重置提示。
  - **条形样式（Codex 风格）**：大号 `XX% 剩余` + 粗圆角胶囊进度条 + 左右双栏（Medium）/ 紧凑双行（Small）
- 刷新时距重置一小时以内显示「时:分」倒计时，例如 9 分钟显示为 `0:09`。其余仍显示本地重置日期和时间。
- **Antigravity 专属配置**：支持在「编辑小组件」中多选要展示的模型分桶；长模型组名自动缩写并将 `5h` / `周` 拆为独立胶囊标签，避免截断
  - 中号圆环样式在顶部显示最多四个圆环，第五项在底部单独显示剩余百分比与重置时间。

---

## 7. 验收标准（Acceptance Criteria）

1. **安全与隐私**：
   - 全仓静态审查确认所有凭据文件与 SQLite 均为只读访问（`SQLITE_OPEN_READONLY`），无任何写入/修改/删除逻辑
   - `Snapshots/*.json` 与日志中不包含任何 token、邮箱、用户 ID
   - `MacToolWidgets.appex` 签名权限满足 `app-sandbox = true` 且无网络权限
2. **资源占用**：
   - 空闲态 CPU 接近 `0%`（`ps -o %cpu` 验证），Release 包常驻内存 `< 50 MB`
   - 熄屏或锁屏暂停间隔轮询，保留每日定时刷新。系统睡眠暂停所有刷新，亮屏且解锁后自动刷新
3. **功能闭环**：
   - 菜单栏启动即自动拉取 Codex、Antigravity、Cursor 与已登录的 Gemini 实时数据，支持手动「立即刷新」、阈值通知、Gemini 会话管理与开机自启
   - 桌面小组件库可搜到 `mac_tool` 四个小组件，添加后展示准确且可切换圆环/条形样式，Antigravity 可自定义模型分桶
4. **自动化质量门禁**：
   - `swiftformat --lint .` 0 违规
   - `swiftlint --strict` 0 违规
   - `swift test --package-path Packages/MacToolCore` 全部通过（Mock + 脱敏 Fixture，不访问真实网络与钥匙串）
   - `xcodegen generate && xcodebuild ... build` 通过
5. **自动更新与发布（待完成）**：
   - 集成 Sparkle 2，支持每日自动检查与菜单栏「检查更新…」
   - CI 自动构建、EdDSA 签名并生成 `appcast.xml` 上传至 GitHub Releases

# Provider 接入说明

`mac_tool` 支持 Codex、Antigravity、Cursor、Gemini 四个服务。各 Provider 均实现 `UsageProvider` 协议，数据严格隔离，不交叉展示字段。

## 1. Codex (`CodexProvider`)

- **凭据来源（只读）**：`~/.codex/auth.json`
  - 读取 `tokens.access_token` 与可选的 `tokens.account_id`，仅存于内存
- **用量接口**：`GET https://chatgpt.com/backend-api/wham/usage`（非官方接口，可能变化）
  - 请求头：`Authorization: Bearer <access_token>`、`ChatGPT-Account-Id: <account_id>`
- **字段映射**：
  - `plan_type` → `planName`（Plus / Pro / Team 等）
  - `rate_limit.primary_window` → 主窗口（5 小时会话，展示剩余百分比与 `reset_at`）
  - `rate_limit.secondary_window` → 次窗口（周额度，展示剩余百分比与 `reset_at`）
- **单测与脱敏样本**：`CodexProviderTests.swift`、`codex_auth_valid.json`、`codex_usage_valid.json`

## 2. Cursor (`CursorProvider`)

- **凭据来源（只读）**：`~/Library/Application Support/Cursor/User/globalStorage/state.vscdb`
  - 严格使用 `sqlite3_open_v2(..., SQLITE_OPEN_READONLY, ...)` 打开
  - 读取 `ItemTable` 中的 `cursorAuth/accessToken` 与 `cursorAuth/stripeMembershipType`
- **新版加密凭据兼容**：
  - 旧版 Cursor 直接存明文 JWT
  - 新版 Cursor 使用 `cursor-safe-storage:v1:<base64>`（Chromium `v10` AES-128-CBC）加密
  - 解密时通过 `Security.framework` 只读 macOS 钥匙串条目 `"Cursor Safe Storage"`（账号 `"Cursor Key"`），并使用 `CommonCrypto`（PBKDF2-HMAC-SHA1 + AES-128-CBC）在内存中解密
  - **内存密钥缓存**：派生出的 16 字节 AES 密钥仅缓存在进程内存中，同一进程生命周期内最多读取一次钥匙串，不会在每 5 分钟轮询时重复弹窗
  - **本地开发签名说明**：使用 ad-hoc 签名（`-`）时，每次重新编译都会改变二进制哈希（CDHash），macOS 钥匙串会将其视为新程序而重新弹出授权框；使用稳定的开发证书或正式发布签名后，点一次「始终允许」即可持久生效
- **用量接口**：`POST https://api2.cursor.sh/aiserver.v1.DashboardService/GetCurrentPeriodUsage`（ConnectRPC 非官方接口，可能变化）
  - 请求头：`Authorization: Bearer <token>`、`Content-Type: application/json`、`Connect-Protocol-Version: 1`
  - Grok Bot 周额度使用同一 Cursor 域名与登录态请求 `DashboardService/GetSandUsageStatus`。这是 Grok Bot 客户端使用的非官方接口，可能变化。请求失败时仍显示月度用量。
- **字段映射**：
  - `planUsage.totalPercentUsed`（或 `includedSpend / limit`）→ 主窗口（本月总计，展示剩余百分比与 `billingCycleEnd`）
  - `planUsage.apiPercentUsed` → 次窗口（API 额度）
  - `hasNonZeroIncludedLimit` 为真且非企业合用额度时，`usagePercent` 与 `nextResetTimestampUtc` → Grok Bot 周额度。周额度按接口返回的重置时间显示。
- **单测与脱敏样本**：`CursorProviderTests.swift`、`cursor_usage_valid.json`、`cursor_grok_bot_weekly.json`

## 3. Antigravity (`AntigravityProvider`)

- **连接信息来源（只读）**：`~/.gemini/antigravity/daemon/*.json`
  - 按修改时间倒序扫描，读取本机守护进程的 `httpPort` 与 `csrfToken`（仅存于内存）；如存在已退出进程的旧文件会自动跳过回退
- **用量接口**：仅访问本机回环地址 `http://127.0.0.1:<httpPort>`（无外部域名请求，无需钥匙串弹窗）
  - **主接口**：`POST /exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary`（按模型组与 `weekly` / `5h` 窗口分桶，与 Antigravity 官方额度页 1:1 对应且无重复档位）
  - **补充接口**：顺序调用 `GetUserStatus` 获取套餐名（可选，失败不影响主额度数据）；若旧版守护进程不支持 `RetrieveUserQuotaSummary`（返回 404 / 501），自动回退至 `GetUserStatus`
- **小组件自定义**：
  - 支持在桌面右键 →「编辑小组件」中切换圆环/条形样式，并多选要展示的模型分桶
- **单测与脱敏样本**：`AntigravityProviderTests.swift`、`antigravity_quota_summary_valid.json`、`antigravity_user_status_valid.json`（测试样本严禁出现未公开发布的模型名）

## 4. Gemini (`GeminiProvider`)

- **凭据来源（ADR 0007 局部例外：自管钥匙串会话）**：
  - 不读取本地 Chrome Cookie，不逆向或硬编码本地 `Gemini.app` 私有密钥
  - 会话 Cookie 仅保存在 `mac_tool` 自管 macOS Keychain 条目（`com.sadlll.mac-tool.gemini-session`）与进程内存缓存中，不落盘到快照、日志或 `UserDefaults`
  - **主登录路径（按需原生 `WKWebView`）**：在设置页「账户关联」点击「登录 Gemini…」按需打开非持久化 `WKWebView` 窗口（严格限制导航与弹窗白名单为 Google / Gemini 认证域名），登录到达 `gemini.google.com/usage` 并保存认证 Cookie 后**立即关闭并销毁 `WKWebView` 与临时存储**，再异步触发额度同步，日常空闲不驻留任何 WebKit 进程
  - **兜底与退出路径**：提供折叠的「高级：手动导入 Cookie」兜底入口（兼容 `Cookie:` 请求头或分号分隔键值对，校验 `__Secure-1PSID` / `__Secure-3PSID` / `SID`）与一键「退出登录」（清除自管钥匙串会话、调度器状态与共享快照）
- **用量接口**：`GET https://gemini.google.com/usage`（非官方网页 SSR 接口，可能变化）
  - 后台轮询严格使用 `EphemeralHTTPClient(allowsCrossHostRedirects: false)`，域名白名单仅限 `gemini.google.com`，自动继承系统代理，不向外部登录域静默发起轮询请求
  - 解析 SSR HTML 中的 `<script type="application/json" data-bg3-relay-preload>` 预加载块（同时兼容直接传入同源 GraphQL JSON 响应），提取 `data.viewer.if_can_see_usage_limits.rpcs.getUsageInfo`，不依赖易变的静态 `query_signature` Hash
- **字段映射与错误降级**：
  - `subscriptionTier` → `planName`（`TIER1` → `Pro`、`TIER2` → `Ultra`、`TIER_HELIUM` / `PLUS` → `Plus`、`FREE` / `TIER0` → `Free`）
  - `GXU_FIVE_HOURLY` → 主窗口 `session_5h`（`5 小时会话`，`percentageUsed * 100` 钳位至 `0...100`，ISO-8601 含小数秒重置时间）
  - `GXU_WEEKLY` → 次窗口 `weekly`（`周额度`，`percentageUsed * 100` 钳位至 `0...100`）
  - 可选 `OVERAGE_CREDITS` → `billingSummary`（`额外 AI Credits 剩余 <数量>`），仅在菜单栏展示
  - 未登录返回 `.missing` / `.credentialMissing`；HTTP 401/403 或重定向至 `accounts.google.com` 返回 `.unauthorized`；未开通限额页（`canSeeUsageLimits == false`）或格式变化返回 `.unsupportedFormat`
- **单测与脱敏样本**：`GeminiProviderTests.swift`、`gemini_usage_ssr_valid.html`、`gemini_usage_graphql_overage.json`、`gemini_usage_disabled.html`

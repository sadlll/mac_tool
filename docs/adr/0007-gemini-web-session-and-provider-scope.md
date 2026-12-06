# ADR 0007：扩展支持 Gemini 服务并为其设立网页会话局部例外

- **状态**：已采纳（2026-12-06）
- **关联**：扩展 [ADR 0001](./0001-readonly-local-credentials.md)（局部例外）

## 背景

`mac_tool` 早期约定仅支持 Codex、Antigravity、Cursor 三个服务，且所有服务均严格遵循 ADR 0001（只读复用本机已有登录态，不自建登录 WebView、不手动导入凭据）。

现决定新增第 4 个一等公民 Provider：**Gemini**（监控 Google 消费级/订阅版 Gemini 的 5 小时与周额度窗口）。在设计阶段对三种接入路线进行了实测权衡：

1. **只读本地 `Gemini.app`（`com.google.GeminiMacOS`）**：
   - 虽然可读取 `account_config` 并借助 Login Keychain `"Gemini Safe Storage"` 在内存中 AES-256-GCM 解密 `Data/<alias>/auth`，但该文件**仅持久化 `refresh_token`，不落盘短期 `access_token`**。
   - 调用 `https://www.googleapis.com/oauth2/v4/token` 换取 `access_token` 时服务端要求提供 `Gemini.app` 的 `client_secret`，而该密钥编译在客户端二进制内部。开源仓库严禁硬编码第三方私有 `client_secret`，运行时从二进制逆向提取亦过于脆弱（随客户端更新极易失效）。
2. **只读本地 Chrome `Cookies` 数据库**：
   - 在现代 macOS 上读取 `~/Library/Application Support/Google/Chrome/Default/Cookies` 会被系统拦截（`Operation not permitted`），强制要求用户授予「完整磁盘访问权限（Full Disk Access）」并读取 `"Chrome Safe Storage"`，权限面过大，违背最小权限原则。
3. **为 Gemini 设立局部例外：按需 `WKWebView` 网页登录 + 自管 Keychain 会话**：
   - 仅访问 `gemini.google.com/usage` 对应的网页用量接口（`GET /_/BardChatUi/graphql/schemas/GEMINI_WEB_GRAPHQL/executeQuery` 或 `/usage` SSR 数据），无需 Full Disk Access，也不触碰 Chrome 或 `Gemini.app` 的任何私有文件与二进制。

## 决策

1. **范围扩展**：将 `mac_tool` 支持的服务范围从 3 家正式扩展为 4 家——`Codex`、`Antigravity`、`Cursor`、`Gemini`，四家均作为一等公民 Provider（菜单栏卡片、独立桌面小组件、共享快照、阈值提醒、数据严格隔离）。
2. **ADR 0001 局部例外（仅限 Gemini）**：
   - Codex、Antigravity、Cursor **继续严格遵守 ADR 0001**，保持纯只读复用本机登录态。
   - 仅为 Gemini 在设置页提供**「登录 Gemini…」**与**「退出登录」**操作：点击登录时按需弹出原生 `WKWebView`（Apple 系统框架，零第三方依赖，自动继承系统代理）完成 `gemini.google.com` 登录，成功后**立即关闭并销毁 `WKWebView`**；另提供折叠的「高级：手动导入 Cookie」兜底入口以应对 Google 登录页拦截嵌入式 WebView 的情况。
   - 会话 Cookie 仅保存于 `mac_tool` 自管的 macOS Keychain 条目中（不写入快照、日志、`UserDefaults` 或共享目录）；日常后台轮询一律使用 `URLSessionConfiguration.ephemeral` 发起纯轻量 HTTP 请求，后台轮询域名**仅限 `gemini.google.com`**（交互式登录窗口按需允许 `accounts.google.com` 及登录静态域）。
3. **接口解析与抗变更**：主路径直接请求 `GET https://gemini.google.com/usage`，从 SSR HTML 的 `<script type="application/json" data-bg3-relay-preload>` 预加载块中提取 `viewer.if_can_see_usage_limits.rpcs.getUsageInfo`（与 `GEMINI_WEB_GRAPHQL/executeQuery` 返回结构同源，且**不依赖会随前端发版变化的静态 `query_signature` Hash**）；`percentageUsed` 按官方前端实测为 `0.0...1.0` 小数（乘以 `100` 得百分比）。若返回结构变化则严格返回 `ProviderError.unsupportedFormat`，若重定向至登录页或 401/403 则返回 `ProviderError.unauthorized`。

## 后果

- **正面**：避免要求 Full Disk Access、避免逆向或硬编码第三方 `client_secret`、保持零第三方依赖与空闲态低资源占用（无常驻 WebKit 进程，守住 `< 50 MB` 内存与 `~0%` CPU 目标）。
- **负面 / 约束**：
  - 用户使用 Gemini 监控需在 `mac_tool` 设置页手动登录一次（不再是零登录体验）；
  - Google 网页会话 Cookie 可能因轮换或风控过期，过期时返回 `ProviderError.unauthorized`、进入指数退避并提示用户重新登录；
  - 需同步更新 `docs/SPEC.md`、`docs/PROVIDERS.md` 与 `AGENTS.md` 中的服务范围与网络域名白名单说明。

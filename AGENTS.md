# AGENTS.md

本文件为 AI 编程助手（Codex、Antigravity、Cursor、Claude Code 等）和人类贡献者提供本仓库的协作约定。修改代码前请完整阅读。

项目功能、架构图和隐私说明见 [README.md](./README.md)；需求规格、数据模型与验收标准见 [docs/SPEC.md](./docs/SPEC.md)；关键技术选型见 [docs/adr/](./docs/adr/)，调整已采纳的 ADR 时须同步更新或新增 ADR 记录。

## 角色定位

- **AI（你）是本代码库的负责人和长期维护者**，对代码质量、架构演进、技术债务治理与长期可维护性全权负责。
- **代码如何设计由你自主决定**：模块划分、抽象边界、接口设计、实现细节与重构方案均由你从长期维护视角直接拍板，无需逐项请示，遵循本文件的决策优先级与安全红线即可。
- 变更已采纳的架构决策时，同步更新或补充对应的 ADR（`docs/adr/`），保持设计文档与代码一致。

## 决策优先级

几个目标冲突时，按以下顺序取舍：

1. **安全**：Codex / Antigravity / Cursor 凭据严格只读；Gemini 仅在 `mac_tool` 自管钥匙串保存网页会话（ADR 0007）；所有凭据只在内存中使用、不写入日志与共享缓存、不外传
2. **低资源占用**：空闲时 CPU 接近 0%，常驻内存小于 50 MB
3. **精简**：只支持 Codex、Antigravity、Cursor、Gemini 四个服务，不接受新增其他服务的 PR
4. **可维护**：Provider 之间相互隔离，核心逻辑可以单独测试

## 技术约束

- Swift 5.10+，启用 Strict Concurrency；最低支持 macOS 14.0，不要为了兼容更低版本写降级代码
- 工程只由 `project.yml`（XcodeGen）定义，不要手动修改生成的 `.xcodeproj`
- 运行时第三方依赖**只允许 Sparkle 2**，其余只用 Apple 系统框架
- 测试用 XCTest / Swift Testing，格式和 Lint 以仓库内的 SwiftFormat / SwiftLint 配置为准

## 代码放在哪里

```text
project.yml                 # 唯一的工程定义来源
App/                        # 主应用：菜单栏 UI、设置、调度、通知、更新
Widgets/                    # Widget Extension：只负责渲染
Packages/MacToolCore/
  Sources/MacToolCore/
    Models/                 # UsageSnapshot 等可 Codable 的值类型
    Providers/              # CodexProvider / CursorProvider / AntigravityProvider / GeminiProvider
    Credentials/            # 各工具本地凭据只读读取器与 Gemini 自管会话存储
    Storage/                # App Group 共享缓存读写
  Tests/MacToolCoreTests/   # 单元测试与 Fixtures
Resources/                  # 资源、Localizable.xcstrings
Scripts/                    # 开发与发布脚本（run.sh、release.sh 等）
```

## 常用命令

```bash
xcodegen generate                                       # 修改 project.yml 后必须执行
xcodebuild -project mac_tool.xcodeproj -scheme mac_tool build
swift test --package-path Packages/MacToolCore          # 核心逻辑测试
swift test --package-path Packages/MacToolCore --filter CodexProviderTests   # 只跑相关测试
swiftlint --strict
swiftformat --lint .
```

- 迭代过程中只跑相关测试，只对改动过的文件做格式化和 Lint
- 提交前，完整测试与 Lint 必须全部通过

## 架构约束（必须遵守）

### 进程边界

- **主应用不开沙盒**，可以读取 `~/.codex`、`~/Library/Application Support/Cursor` 等路径
- **Widget Extension 必须开沙盒**，并且：
  - 禁止发起网络请求
  - 禁止读取任何凭据
  - 只能通过 App Group（`group.<bundle-prefix>.mac_tool`）读取 `UsageSnapshot` 缓存
- 主应用写完缓存后调用 `WidgetCenter.shared.reloadTimelines(ofKind:)` 通知小组件刷新

### Provider 规范

每个服务实现统一协议，新增或修改 Provider 时不能影响其他 Provider：

```swift
public protocol UsageProvider: Sendable {
    var id: ProviderID { get }
    func detectCredential() async -> CredentialStatus
    func fetchUsage() async throws -> UsageSnapshot
}
```

- 接口地址、字段映射集中放在对应 Provider 内，不要散落到其他地方
- **各 Provider 的数据相互隔离**：渲染某个服务时，禁止显示来自其他服务的身份、套餐或用量字段
- 解析逻辑必须有基于 **脱敏 Fixture JSON** 的单元测试
- 遇到非官方接口时，在代码注释里写明来源和“可能变化”；格式变化时返回明确的 `ProviderError`，不能崩溃，也不能显示错误的数据

### 凭据与隐私（红线）

- 只读：**禁止**写入、修改、刷新或删除其他工具的凭据文件或数据库（Gemini 仅允许读写 `mac_tool` 自管 Keychain 项，遵循 ADR 0007）
  - 读取 SQLite（如 Cursor 的 `state.vscdb`）时必须用只读模式打开（`SQLITE_OPEN_READONLY`）
- 凭据只存在内存中（或 Gemini 自管 Keychain），**禁止**写入日志、快照缓存、`UserDefaults` 或共享容器
- 日志使用 `os.Logger`，涉及 token、Cookie、邮箱等敏感字段时用 `privacy: .private`
- **禁止**添加任何遥测、统计或崩溃上报 SDK
- 网络请求只能发往以下域名：
  - 各服务的官方域名（只能用对应 Provider 自己的域名；Gemini 后台轮询仅限 `gemini.google.com`）
  - 自动更新：`github.com`、`objects.githubusercontent.com`（appcast 和安装包）

### 资源占用

- 调度统一由 `UsageScheduler` 负责，禁止在其他地方自己建 `Timer` 去轮询
- 监听 `NSWorkspace` 的睡眠、唤醒和锁屏通知：睡眠时暂停，唤醒后立即刷新一次
- 失败时按指数退避重试（上限 30 分钟），禁止紧密循环重试
- 使用 `URLSession` 的 ephemeral 配置，不缓存响应
- Widget Timeline 的刷新策略由主应用触发，不依赖系统频繁调用 `getTimeline`

### 自动更新（Sparkle）

- 更新逻辑只放在 `App/Update/`，通过 `SPUStandardUpdaterController` 接入，不要自己实现下载和替换
- 默认行为：每 24 小时自动检查一次，发现新版本弹窗询问是否安装；菜单栏提供“检查更新…”；设置里可以开启“自动下载并安装”或关闭自动检查
- 只发布稳定版，不设 Beta 通道
- `SUFeedURL` 必须用 HTTPS，`SUPublicEDKey` 写在 `Info.plist` 中；**禁止**关闭 EdDSA 签名校验
- EdDSA **私钥**只能放在 GitHub Actions Secret（`SPARKLE_PRIVATE_KEY`）里，**禁止**出现在仓库、日志或本地脚本中；**禁止**更换现有公钥，否则已安装的用户将无法再收到更新
- appcast 和安装包由 CI 的发布流程生成、签名并上传，**禁止在本地手动发布**
- Sparkle 的版本升级要单独提 PR，并在描述中标注安全审查

## 代码规范

- 遵循 [Swift API Design Guidelines](https://www.swift.org/documentation/api-design-guidelines/)
- 格式：4 空格缩进，每行不超过 120 字符，以 SwiftFormat 配置为准，不要手动改变格式风格
- 优先使用 `struct`、`enum` 和 `actor`
- 状态管理用 Observation：模型标注 `@Observable`，持有方用 `@State`，视图中用 `@Bindable`；**禁止**使用 `ObservableObject`、`@ObservedObject`、`@StateObject`
- 并发统一使用 `async/await`，不要新增 Combine 或 GCD 回调风格的代码
- `async let` 视为代码审查的警示信号：必需任务和可选任务混在一起时，改用顺序 `await` 或 `withThrowingTaskGroup`，并显式处理可选任务的失败
- 禁止使用 `try!`、强制解包 `!`（测试代码除外）
- 用户可见的字符串统一放到 `Localizable.xcstrings`，界面语言为中文
- 公共 API 写 `///` 文档注释
- 单个文件尽量不超过 400 行

## 测试要求

- `MacToolCore` 中的解析、额度计算、重置时间换算逻辑必须有单元测试
- Fixture 放在 `Tests/MacToolCoreTests/Fixtures/`，**必须脱敏**（不包含真实 token、邮箱、用户 ID）
- Fixture 和测试代码中的模型名只能用**已公开发布**的模型名或明显虚构的名称，禁止出现未发布的模型名
- 测试中禁止访问真实网络或读取真实凭据，用协议注入 Mock
- 菜单与界面逻辑通过状态/模型层测试，不要在 CI 中构造真实的 `NSStatusBar` / `NSMenu`（无界面环境下很不稳定）

## 工作流程：分支与 PR

**所有改动都通过 PR 合入 `main`，禁止直接向 `main` 提交或推送。**

### 1. 开分支

- 每个任务都从最新的 `main` 拉一个新分支：

  ```bash
  git fetch origin
  git switch -c feat/codex-weekly-quota origin/main
  ```

- 分支命名：`feat/xxx`、`fix/xxx`、`docs/xxx`、`chore/xxx`、`refactor/xxx`
- 开始前先看 `git status`：保留维护者在本地已有的未提交修改，不要覆盖、`stash` 后丢弃，也不要把它们混进自己的提交
- 一个分支、一个 PR 只做一件事，不要顺手提交无关改动

### 2. 提交

- Commit 信息遵循 Conventional Commits，例如：`feat(codex): 支持周额度解析`
- **禁止提交**：`*.xcodeproj`（由 XcodeGen 生成）、`DerivedData/`、`.build/`、任何真实凭据、抓包数据或签名私钥

### 3. 本地验证

推送前在本地跑完 [常用命令](#常用命令) 中的完整测试、`swiftlint --strict` 和 `swiftformat --lint .`，全部通过后再开 PR。

### 4. 开 PR

```bash
git push -u origin HEAD
gh pr create --base main --fill
```

PR 描述必须包含：

- **动机**：为什么要改
- **改动**：改了什么
- **验证**：实际执行过的命令和结果（没跑过的不要写）；UI 改动附截图或 GIF
- **安全审查**：如果属于下面的“敏感改动”，在描述开头写明，并加上 `security-review` 标签

### 5. 等 CI

- 用 `gh pr checks --watch` 只等待这个 PR 的检查结果，检查结束就停止等待
- 不要为了重跑检查推送空提交，也不要去监听已合并的旧分支
- CI 失败时在同一分支上修复并推送，不要另开 PR

### 6. 合并

- **全部 PR 在 CI 检查通过后，由 AI 自己用 squash 方式合并**，不再停下来等人工点合并
- 如果涉及以下“敏感改动”，仍须在 PR 描述开头写明安全说明并加上 `security-review` 标签，方便事后审计：
  - 凭据读取逻辑（`Credentials/`）或凭据相关的文件路径
  - 网络请求的域名
  - 沙盒与权限（`*.entitlements`、App Group、`Info.plist` 中的权限声明）
  - 自动更新（`App/Update/`、`SUFeedURL`、`SUPublicEDKey`、Sparkle 版本）
  - 发布与 CI（`.github/workflows/`、`Scripts/release*`、签名与公证配置）
  - 新增任何第三方依赖

合并命令：

```bash
gh pr merge --squash --delete-branch
git switch main && git pull --ff-only
git branch -d <分支名>
```

- 合并后删除远程和本地的功能分支；不要删 `main`，也不要删还有未合并提交或未关闭 PR 的分支

### 7. 正式发布

- 推送 `vX.Y.Z` tag 会触发 GitHub Actions 发布流程。维护者可以直接推送。
- **确认的 Bug 修复默认发布补丁版**：AI 完成本地验证，等 PR 的 CI 通过并合入 `main` 后，将最新稳定版的补丁号加一（例如 `v0.1.2` → `v0.1.3`），直接推送发布 tag，无需逐次向维护者确认。维护者明确指定的版本、发布范围或暂缓要求优先。
- 维护者也可明确要求发布指定版本或推送指定 tag。仅要求创建 tag 时，只创建本地 tag。
- 推送前核对待发布改动、版本和 tag 指向的 `main` 提交。构建、签名和上传由 GitHub Actions 完成。AI 跟踪发布工作流直至结束，核对 GitHub Release、安装包与签名的 Sparkle 更新清单，并如实报告结果。

### 8. 如实汇报

- 汇报结果时写清楚：PR 链接、是否已合并、跑过哪些验证
- 本地验证没跑或 CI 失败时，要明确说出来，不能把“已开 PR”说成“已完成”

## AI 助手工作守则

1. 动手前先读本文件、[docs/SPEC.md](./docs/SPEC.md)、相关 ADR（`docs/adr/`）和对应 Provider 的代码，不要凭空假设接口格式或无故推翻既有决策
2. 修改 `project.yml` 后执行 `xcodegen generate`，确认能编译通过
3. 不确定某个接口的返回结构时，**先问维护者**，不要编造字段
4. **未经维护者明确要求，禁止对真实账号做任何验证**：不要读取真实凭据、调用真实用量接口，也不要运行可能弹出钥匙串授权框的命令；一律用解析测试、Mock 和 Fixture
5. 需要验证 UI 或运行时行为时，先结束旧进程再启动新编译的版本，确认运行的不是旧的二进制；小组件改动后可能还需要重新添加小组件才能生效
6. 除 Sparkle 外不要引入第三方依赖；确实需要的话，在 PR 里说明理由
7. 不要为了让测试通过而删掉测试或断言
8. 敏感改动仍须在 PR 描述开头写明安全说明并加上 `security-review` 标签，CI 通过后由 AI 自动 squash 合并

## Agent skills

### Issue tracker

本仓库通过 GitHub Issues（`sadlll/mac_tool`，使用 `gh` CLI）追踪需求、规格与任务。详见 `docs/agents/issue-tracker.md`。

### Triage labels

沿用 5 个默认 triage 标签（`needs-triage`、`needs-info`、`ready-for-agent`、`ready-for-human`、`wontfix`）。详见 `docs/agents/triage-labels.md`。

### Domain docs

采用单上下文（single-context）布局（根目录 `GLOSSARY.md` + `docs/adr/`）。详见 `docs/agents/domain.md`。

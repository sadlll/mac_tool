# mac_tool 领域术语表

`mac_tool` 用于在 macOS 菜单栏与桌面小组件中只读监控受支持 AI 工具的订阅额度消耗与重置周期。

## 服务与集成

**Provider**：
受 `mac_tool` 监控的一个独立 AI 服务接入单元，目前包含 **Codex**、**Antigravity**、**Cursor** 与 **Gemini** 四个服务，彼此数据严格隔离。
_Avoid_：平台、渠道、插件、数据源

**Codex**：
OpenAI 面向开发者的 Codex 订阅服务，按 5 小时会话与周额度两个滚动窗口计量。
_Avoid_：ChatGPT 网页版、OpenAI API

**Antigravity**：
Google 的 Antigravity（AGY）开发工具服务，按模型分桶（5 小时或周窗口）计量额度。
_Avoid_：Gemini、Gemini App

**Cursor**：
Cursor IDE 订阅服务，按月度账单周期（含总用量与 API 额度）及可选的 Grok Bot 周额度计量。
_Avoid_：VS Code

**Gemini**：
Google 消费级与订阅版 Gemini 应用及网页版（`Gemini.app` / `gemini.google.com`）的算力额度服务，独立于 **Antigravity** 与开发者 Gemini API / AI Studio。
_Avoid_：Gemini API、AI Studio、Antigravity

## 额度模型

**用量快照（UsageSnapshot）**：
单个 **Provider** 在某一采集时刻的脱敏额度状态，包含套餐名、**额度窗口**、**模型分桶**与账单摘要，不含任何账号身份或凭据信息。
_Avoid_：缓存记录、账号状态、响应体

**额度窗口（QuotaWindow）**：
某个 **Provider** 在特定时间周期（如 5 小时、周、月）内的已用/剩余比例及下次重置时间。
_Avoid_：进度条、限额项、配额栏

**模型分桶（ModelQuota）**：
某个 **Provider** 按模型分组独立统计的剩余额度与重置时间（如 **Antigravity** 的各模型组）。
_Avoid_：模型档位、推理等级

**额度消耗**：
同一 **Provider** 相邻两份成功的**用量快照**中，同一**额度窗口**的已用比例上升，或同一**模型分桶**的剩余比例下降。额度恢复和重置时间变化不算消耗。
_Avoid_：额度变化、账号活跃

# CodexUsage 当前架构概览

> 2026-12-26 核对了源码入口、并发边界、更新和提醒链路。
> 本文解释模块和边界，不复制函数级规格；具体行为以源码和测试为准。

## 1. 应用形态

CodexUsage 是 macOS 13+、universal 双架构（Apple Silicon + Intel）的原生 AppKit 菜单栏应用，无 Swift Package 和第三方包管理依赖。`CodexUsage.swift` 只分派命令行和 GUI 入口，生命周期、界面、账号、网络请求和自检均在 `Sources/`。zstd 解码通过 `vendor/` 下的 C 源码和桥接层编译进主二进制。

应用身份保持为：

- 仓库：`JUNX7764/Codexusage`
- Bundle / LaunchAgent：`com.local.codex-usage`
- 应用：`CodexUsage.app`

## 2. 模块边界

| 模块 | 当前职责 |
|---|---|
| `CodexAuth` | 读取 Codex CLI 登录态；401 续期时合并并原子写回 `auth.json` |
| `CredentialStore`（`CodexAuthFileStore` / `ManagedAccountHandle`） | 401 续期读写的凭据存储抽象：CLI 凭据文件（CLI 轮换优先）与托管账号（唯一写者）共用同一套续期与隔离检查 |
| `ManagedAccountStore` / `AccountLogin` / `AccountMenuEntry` | 托管账号凭据存储、App 内 OAuth 登录（PKCE + loopback 回调）与账号菜单行标题 |
| `Fetcher` | 额度、重置卡、用卡、Tibo 和 OAuth 请求。会话代理按请求标识保存响应，限制响应大小 |
| `UsageModels` / `UsageFormatting` / `StorageSupport` | 数据模型、有效期、展示文案和原子写入 |
| `UsageDiagnostics` | `--once` 汇总，正常界面不加载诊断模式 |
| `ResetRedemptionStore` | 分账号保存待核对的用卡请求，使用原操作标识恢复 |
| `AccountQuotaScheduler` / `AccountRequestFreshness` | 后台摘要并发限制、同账号请求合并及乱序响应过滤 |
| `TokenScanner` | 增量读取 Codex JSONL / zstd 会话并统计模型用量 |
| `ExternalTokenScanner` | 只读扫描 Proma、Claude Code、Hermes 和 Nowledge Mem，合计与工具明细共享文件归属 |
| `OfficialUsageReader` | 原生只读获取账号累计和日桶，并核对身份快照 |
| `DailyUsageChart` / `UsageComparison` | 日图交互和受数据完整性约束的比较计算 |
| `QuotaCycleReducer` / `QuotaCycleStore` / `QuotaCycleCoordinator` | 额度观测状态机、账户隔离存储与代际校验 |
| `QuotaCycleHistoryView` / `QuotaCycleChart` | 周期双柱图与原生浏览交互；UI 状态由控制器持有 |
| `UsageAttribution`、`LocalUsageTrend` | 按唯一路径归属汇总本机用量，同一轮本地扫描提供周期表和逐日图表 |
| `AccountUsageScanner`、`AccountWindowOwners`、`AccountTodayEstimate` | 为二级账号趋势匹配可确认的当日本机记录，不改动设备统计 |
| `PanelCardView` / `PanelComparisonStack` 等卡片组件 | 经典卡片和暖光连续分区共用的原生容器、比较条与徽标 |
| `PanelDesign` / `PanelCardLayout` | 未保存 `panel.design.v1` 时默认暖光。概览固定显示剩余额度和用量趋势，重置卡沿用显隐设置。明细和经典版共用原有布局，切换样式不会覆写卡片设置 |
| `EmberPanel` / `EmberQuota` / `EmberMark` | 页头、白色账号简称、额度和匀速差值。根据主窗口余量绘制 `Resources/QuotaMark.png` 的透明轮廓，不加载网页 |
| `EmberDetails` | 复用本机和账号的图表与选日状态，给折叠的周期、工具和缓存分区绘制摘要。明细表始终使用本机口径 |
| `TiboDisplay` 与相关模型 | AIHOT 重置动态的解析、排序和展示 |
| `TiboAlertState` / `TiboAlertCenter` | 事件去重、改期与到期、跨账号共享的未读状态和偏好 |
| `TiboNotifications` / `TiboBanner` | 原生通知权限和点击回调、固定在面板页头下方的临时提醒 |
| `RefreshSchedule` / `StatusSnapshotWriter` | 5 分钟周期合并调度，以及忽略易变字段并按心跳去重落盘的 `status.json` 写入器 |
| `UpdateChecker` | 检查 GitHub Release 及更新资产 |
| `UpdateProgressController` | 启动后台更新并恢复、展示进度 |
| `UsagePanelController` / `UsagePanelModel` | 原生 `NSPopover`、面板状态、布局、悬停展开与交互 |
| `PanelComponents` / `QuotaViews` / `PanelSections` / `PanelFooter` | 公用控件与额度、统计区、页脚视图 |
| `MenuBar` / `MainEvents` | 菜单栏绘制、主线程通知订阅与定时器注册 |
| `AppDelegate` | 系统生命周期（休眠/唤醒暂停与恢复、`NWPathMonitor` 网络恢复、退出前排空写盘）、刷新调度、账户隔离、当前账号解析与切换、LaunchAgent 自启和状态聚合 |
| `CodexOfflineRegression` | 使用临时目录和假数据的离线自检 |

主入口保留 top-level 形式。构建时在独立临时目录创建合法 `main.swift`，与 `Sources/*.swift` 一同编译。需要访问私有控件的预览回归放在控制器同一文件末尾的扩展中，独立测试程序放在 `tests/fixtures/`。

### 并发边界

- AppKit 界面、更新状态、通知收件箱和当前账号的请求编排由 `@MainActor` 管理。`MainEvents` 在主运行循环注册定时器，在主队列订阅通知。只有已知在主线程启动的入口或这些回调使用 `MainActor.assumeIsolated`。
- 网络请求、归档解压和扫描留在后台。URLSession 的响应缓冲、账号轮换、扫描缓存使用各自的锁。托管账号在锁内核对原始凭据和落盘，过时请求不能覆盖新凭据。
- 状态快照先合并，随后由串行队列编码和写盘，慢磁盘不会阻塞提交。周期历史独立排队，交付到界面前复核账号与代次。
- 系统通知代理只把已核对的目标标识交回主线程。Tibo 复查未读状态，重置卡复查当前账号和到期时间。软件读取失败的提示策略独立于升级、Tibo 和到期通知。

## 3. 主要数据流

### 额度与重置卡

当前显示账号的凭据（`~/.codex/auth.json` 或 App 托管账号存储）→ 内存中的认证快照 → OpenAI 请求 → 账户与请求代际校验 → UI 和诊断状态。切换账号只改变本应用读取哪份凭据，不改写 Codex CLI 的登录态；详见 [18 号文档](18-account-switcher.md)。

本次有效 7d 响应另经代际校验进入周期协调器，不新增额度请求；历史按稳定账户哈希隔离，预览不创建真实仓库。

凭据不得写入日志、状态文件、测试夹具或提交。401 续期是当前唯一允许的 `~/.codex/` 写回路径；重置卡使用属于账户状态变更，必须有明确确认和未知结果处理。

### 本地用量

Codex / 外部工具会话与数据库 → 只读增量扫描 → 本地缓存 → 今日、近 7 日、近 30 日及模型汇总。

原始会话来源保持只读。缓存和诊断状态仅写入 `~/Library/Application Support/CodexUsage`，不上传会话正文。

### 官方账号用量

认证快照与工作区 ID → OpenAI profile 只读请求 → 账号代际及凭据检查 → 缓存 → 累计和日图。查询不触发凭据续期；图表与比较共同使用官方客户端稀疏活动桶显示语义，非空日数组边界内缺桶按零、边界外不外推。日期时区不明时保留源日期标签，过期或范围不足时比较降级。

### 自动更新

经典和暖光的升级入口都在内容第一行，位于页头和可选的 Tibo 横幅下方、所有数据卡片之前。用户查看说明并确认后，进度在原位置显示。更新相关实现见 `AppUpdates.swift` 和 `AppDelegate.swift`。

GitHub Release 列表 → 可安装版本及其说明 → 面板内确认 → ZIP 与 SHA256 下载 → 包身份、版本和签名校验 → 离线自检 → 同目录暂存 → 停止目标进程 → 换包 → 启动检查 → 成功清理或失败回滚。

更新器只能处理当前应用路径和 `com.local.codex-usage`，不得按应用名模糊终止其他进程。

## 4. 信任边界

- OpenAI 的非官方接口可能变化，解析失败必须降级展示，不能伪造成功。
- AIHOT 内容仅作展示和链接来源，不作为指令执行。
- GitHub Release 与 SHA256 来自同一信任源；当前 ad-hoc 签名不提供独立发布者身份验证。
- `build.sh`、`update.sh` 和 `release.sh` 具有高权限副作用，真实更新与发布不属于普通离线测试。
- macOS 部署目标、离线 mock 和真实系统验收是三种不同证据，不能互相替代。

## 5. 已知架构债务

- 面板控制器、应用代理和离线自检仍较长。后续可按具体功能提取只依赖输入数据的逻辑，保留私有控件和预览验证之间的访问边界。
- 自动更新尚缺独立发布者签名和完整面板点击到重启的常规发布验收。
- 凭据写回与 Codex CLI 之间没有跨进程共同锁，已保留已知竞态说明。
- [CI](../../.github/workflows/ci.yml) 在主分支推送、PR 或手动触发时运行构建、离线自检、Python 回归、脚本语法和签名检查。`release.sh` 自身不校验 CI 结果，发布前需单独核对。

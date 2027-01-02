# CodexUsage 开发说明

> **当前工程事实源**。构建、测试、发布或权限行为发生变化时，应在同一个提交中更新本文。
> 最近一次离线审查见 [2026-12-26 项目审查与修复记录](project/19-audit-2026-12-26.md)。

## 文档入口与效力

| 文档 | 用途 | 当前效力 |
|---|---|---|
| `README.md` | 功能、安装、更新与隐私说明 | 面向用户的当前说明 |
| `docs/DEVELOPMENT.md` | 构建、测试、发布和验证边界 | 面向维护者的当前说明 |
| `docs/project/02-architecture.md` | 模块、数据流和信任边界 | 当前架构概览，细节以源码为准 |
| `docs/project/07-standards.md` | 修改、测试、凭据和文档约定 | 当前维护约定 |
| `docs/project/10-release.md` | 发布资产、门禁和回滚边界 | 当前发布清单 |
| `docs/project/11-15`（PRD、核验、交接、评审） | 用量总览专项的设计与验收过程记录 | **历史记录**；11 号 PRD 的基础卡片样式仍适用，周期扩展见 17 号文档 |
| [额度周期历史](project/17-quota-cycle-history.md) | 周期计算与历史记录 | 当前维护说明 |
| [账号切换](project/18-account-switcher.md) | 账号隔离、菜单和今日估算 | 当前维护说明 |
| `PLAN.md` | 初始任务书及历次设计记录 | **历史资料，不代表当前行为** |
| `VISUAL_OPTIMIZATION_PLAN.md`、`docs/features/` | 已完成专项的实施记录 | **历史资料，不代表当前行为** |

判断当前行为时，优先级为：**源码与测试 → 本文及 `docs/project/` → 用户 README → 历史计划**。文档与代码冲突时，先修正文档，不得用历史计划证明现状。

## 构建

构建需要带 macOS 26 或更新 SDK 的 Xcode 或 Command Line Tools。应用的部署目标仍为 macOS 13。`build.sh` 产出 arm64 + x86_64 的通用应用，Apple Silicon 上可通过 Rosetta 运行 x86_64 切片的 `--self-test`。

```bash
./build.sh
```

`build.sh` 会重建项目内的 `CodexUsage.app`，替换已有构建产物，并执行 ad-hoc 签名验证。版本号来自 `git describe`。编译器把临时目录里的 `main.swift` 作为唯一顶层入口，自动收集 `Sources/` 第一层的 Swift 文件。

普通构建和暖光预览默认启用 `-strict-concurrency=complete -warn-concurrency`。本地执行 `CODEX_USAGE_WARNINGS_AS_ERRORS=1 ./build.sh` 可复现 CI 的零警告要求。检查包含完整编译和链接，单独执行 `-typecheck` 可能漏掉生成可执行文件时才出现的并发诊断。

正式构建沿用工具链默认的 Swift 语言模式。Python 回归编译独立 Swift 测试程序时显式使用 `-swift-version 6`，并将警告视为错误。通知投递用例还会编译整个 `Sources/` 目录，以便及早发现模块间隔离问题。

## 升级提醒离线回归

在已登录桌面会话中分别运行两种样式。测试用假版本点击面板首行、检查说明并取消，再模拟下载、安装、重复失败和重试成功。每项约 10 秒，检查 7.1 秒时提示仍在、8.6 秒时已经消失。不会联网、下载或替换应用。

```bash
app=./CodexUsage.app/Contents/MacOS/CodexUsage
"$app" --visual-preview-normal --visual-preview-update-test
"$app" --visual-preview-ember --visual-preview-update-test
"$app" --visual-preview-ember --visual-preview-update --visual-preview-hover-test
"$app" --visual-preview-normal --visual-preview-updating --visual-preview-hover-test
```

后两条将面板高度限制为 380pt，用合成指针检查悬停打开时首行没有被滚过。上述开关只在对应预览进程内生效。

通知投递由 `tests/notification_delivery_test.py` 使用独立测试入口、内存偏好和模拟通知中心检查。它用 Swift 6 编译实际模块，模拟授权、拒绝、迟到的回执、撤销和点击，不会向用户请求系统权限。系统通知在真实通知中心中的展示仍需另行验证。

## 暖光版离线预览

暖光额度条的尺寸由 `ExplorerQuotaBarMetrics` 统一定义。左右各留 21pt，首行高 7pt，其余行高 6pt，端部为半圆。只有 7 天额度时，该行仍是 7pt 主条。圆点直径 3.2pt，匀速参考线含 1pt 描边共 4×16pt，悬停差值线高 2pt。经典版额度条仍高 8pt。`--self-test` 检查低余额、零值、满额、刻度避让与差值线，`--visual-preview-ember-test` 校验概览、明细与单窗口实际布局。

点击打开、悬停打开和重开面板时，经典与暖光的卡片、读数、图表和标志都直接显示最终状态，相同数据刷新不重播。只有主动切换风格才播放整页过渡。暖光额度位于首行时，标题栏的深色底衬延伸至滚动回弹区，不改变滚动高度或账号点击范围。

经典与暖光共用 `PanelMotion`，速度为原来的 0.75 倍。按钮反馈约 167ms、内容过渡约 247ms、选中底色和额度条约 327ms、一次性暖光 640ms。悬停驻留、刷新等待和回执保留时间独立计算。正式菜单栏沿用原绘制路径。卡片和按钮在最终位置响应操作，数值标签、选中底色和图形独立过渡。日图和周期图分列生长，鼠标或键盘查看时立即显示终值，离屏或关闭时停止绘制。跨账号、不同截止时刻和失效数据不在新旧额度间插值，正常后台刷新不提示数值变化。局部开合只重建目标分区，视口内展开时按需露出前几行。

`PanelDepth` 只在卡面和按钮上叠加短暂光影。按压时描边收缩回弹，周期与账号切换只移动选中底色。暖光概览和明细沿用同一个日图控件，图下的光边从旧卡底部向新卡底部移动。经典版开合也按视口上沿计算距离，快速反向时读取正在显示的位置。光边不保存文字或图片。暖光标记用玻璃图的透明通道限制光环，从中心向外缘推进，再由底部反光收束。提高对比度或减少透明度时跳过这些光影，减少动态效果时直接呈现终态。

`--visual-preview-motion-test` 检查底栏按钮实际位图、左右边缘点击、暖光明细空格键与焦点、切换风格后的过渡中间值、快速切换周期、关闭和减少动态效果。分别搭配 `--visual-preview-normal` 和 `--visual-preview-ember-sample`。两种风格都检查悬停、点击重开及同数据刷新在首帧和 85ms 后是否静止。`--visual-preview-ember-test` 还会模拟亚像素及大幅下拉，核对接缝颜色和账号命中。日志还会输出卡面宽度和亮度、按压描边缩放、周期底色回弹偏移、开合反向前后的光边位置，以及暖光轮廓半径与底部反射强度。可追加 `--visual-preview-content --visual-preview-scenes=已有目录` 记录假数据图表过渡、周期切换和简化状态。内容视图缓存能看到日图重绘，Core Animation 的中间值以日志中的合成图层读数为准。

在项目根目录执行以下命令。两个目标都需要 macOS 26 或更新的 SDK，应用最低部署版本仍为 macOS 13。

```bash
./build.sh --ember-preview
open ./CodexUsage-Ember.app
```

这个目标启用编译条件 `EMBER_PREVIEW`，用独立标识 `com.local.codex-usage.ember-preview` 生成双架构预览包。它不附带更新脚本，从 Finder 打开时直接显示双账号样例。点击菜单栏的日出图标可以重新打开，使用 **⚙ → 退出暖光预览** 退出。预览使用内存中的演示数据，切换样式和账号都不保存。正式构建仍使用 `./build.sh`。

独立预览包的回归会检查日出图标保持不变、账号菜单没有增删入口、设置中没有开机自启。正式包的预览仍检查铃铛变化、账号管理和开机自启。`--visual-preview-quota-accounts-test` 在经典版检查额度行展开，在暖光版检查五个账号与三个可见标签间的切换。

下面的命令用于已完成普通构建的工作区。GUI 测试需要本机图形会话，逐条执行。第一项验证白色账号名、额度差值、切换账号、图表选日、明细开合和样式切回。随后检查布局设置、账号趋势、提醒和背景切换。

```bash
app=./CodexUsage.app/Contents/MacOS/CodexUsage
"$app" --visual-preview-ember-test --visual-preview-narrow --visual-preview-dark
"$app" --visual-preview-normal --visual-preview-motion-test
"$app" --visual-preview-ember-sample --visual-preview-motion-test --visual-preview-narrow --visual-preview-dark
"$app" --visual-preview-ember-test --visual-preview-scan-error  # 本机扫描过期和失败共用一个图标，恢复后消失
"$app" --visual-preview-ember-test --visual-preview-scan-error --visual-preview-empty-failure  # 同时注入外部工具读取失败
"$app" --visual-preview-ember-sample --visual-preview-hide-cards=quota,tokens --visual-preview-daily-collapsed
"$app" --visual-preview-ember-sample --visual-preview-hide-cards=quota,tokens --visual-preview-details
# 同名不同域名、5H 不适用、双窗口都剩 100%、三账号窄屏下长短标题居中、匿名悬停和账号切换
"$app" --visual-preview-ember-test --visual-preview-ember-domains --visual-preview-narrow
"$app" --visual-preview-ember-sample --visual-preview-ember-domains --visual-preview-hover-test
"$app" --visual-preview-ember --visual-preview-card-settings-test
"$app" --visual-preview-ember --visual-preview-account-switcher-test
"$app" --visual-preview-ember --visual-preview-tibo-multi-test
"$app" --visual-preview-ember --visual-preview-tibo-flow-test
"$app" --visual-preview-ember-sample --visual-preview-details --visual-preview-background-test

# README 中的浅色样例。附加 --visual-preview-dark 可检查深色。
mkdir -p .tmp
"$app" --visual-preview-ember-sample --visual-preview-content --visual-preview-output="$PWD/.tmp/overview.png"
"$app" --visual-preview-ember-sample --visual-preview-ember-pro --visual-preview-details --visual-preview-content --visual-preview-output="$PWD/.tmp/details.png"

# 可选，随离线回归保存九张原生内容图，可附加 --visual-preview-dark --visual-preview-narrow
mkdir -p .tmp/ember-scenes
"$app" --visual-preview-ember-test --visual-preview-content --visual-preview-scenes="$PWD/.tmp/ember-scenes"
```

`--visual-preview-ember-test` 在普通构建中对照菜单栏两行位图和辅助功能标签，并检查额度过渡中断、失效与恢复、减少动态效果、双日和双轮比较、局部展开、滚动恢复及设置。场景图只记录假数据内容视图的最终布局，不包含桌面、系统玻璃合成或动画过程。

`--visual-preview-ember` 也可以搭配已有的三账号、Free、空态、过期、临近重置和等待确认夹具。`--visual-preview-ember-zero` 直接注入五小时窗口余量为零的样例。预览不验证真实账号授权、在线额度、用卡、安装或升级。

## 调试与自检

```bash
# 离线自检：只用临时目录和假凭据，不读真实 Codex 凭据、不访问外网
# （账号切换用例会在 127.0.0.1 的临时端口起一次回调监听）
./CodexUsage.app/Contents/MacOS/CodexUsage --self-test

# 周期状态机／仓库／协调器：仅使用假账号和临时目录
python3 -m unittest discover -s tests -p 'quota_cycle_history_test.py' -v

# 脚本回归：PATH mock 故障注入，不操作真实 app、LaunchAgent 或 GitHub
python3 -m unittest discover -s tests -p '*_test.py'

# Shell 语法检查
bash -n build.sh && bash -n scripts/update.sh && bash -n scripts/release.sh

# 真实自检：读取本机凭据、联网拉一次数据后退出；不属于离线测试。跟随当前显示的账号
# （输出首行 account source 为 cli 或 managed）
./CodexUsage.app/Contents/MacOS/CodexUsage --once
```

固定假数据视觉预览不联网，也不写真实 `status.json`。`--visual-preview-free` 模拟从双窗口切到 30 天窗口，可叠加 `--visual-preview-states` 检查旧值、最后成功时间和失败提示。

```bash
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-normal
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-normal --visual-preview-background-test
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-normal --visual-preview-background=liquidGlass --visual-preview-dark --visual-preview-events
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-normal --visual-preview-background=classicMaterial --visual-preview-confirm-test
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-polish-test
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-summary-test
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-tibo
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-tibo-test
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-tibo-test --visual-preview-pro
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-tibo-test --visual-preview-hide-cards=tibo --visual-preview-narrow --visual-preview-dark
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-card-settings-test
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-quota-accounts --visual-preview-hover-test
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-pace --visual-preview-narrow --visual-preview-estimate-index=1 --visual-preview-content --visual-preview-output=/tmp/codex-pace.png
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-quota-accounts --visual-preview-estimate-index=3 --visual-preview-content --visual-preview-output=/tmp/codex-estimate.png
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-quota-near-reset
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-quota-reset-waiting
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-dark
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-long
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-states
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-empty
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-update
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-updating
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-updating-install
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-narrow
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-pro
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-free
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-free --visual-preview-states
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-tools
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-quota-accounts
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-quota-accounts-test --visual-preview-narrow
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-full
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-daily-collapsed
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview --visual-preview-hover-fixture
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview --visual-preview-events --visual-preview-output=/tmp/codex-hover.png --visual-preview-hover-index=29
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview --visual-preview-hide-cards=quota,resetCards,tibo,quotaHistory,tools,response,cache --visual-preview-popover-test=/tmp/codex-popover
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview --visual-preview-hover-test
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-empty --visual-preview-empty-failure --visual-preview-tools
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview --visual-preview-models
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview --visual-preview-quota-history
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-dark --visual-preview-quota-history=25
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-narrow --visual-preview-quota-history=25 --visual-preview-events
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview --visual-preview-account-switcher
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview --visual-preview-account-switcher-test
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview --visual-preview-account-switcher-click-test
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview --visual-preview-account-switcher-menu --visual-preview-output=/tmp/codex-menu.png
```

`--visual-preview-account-switcher` 注入固定的账号夹具（Codex CLI 当前账号、一个托管账号、一个续期失效账号），不读生产账号存储也不读 `~/.codex`。`-test` 变体检查菜单结构、勾选态、高亮联动与动作接线，并经真实动作链切换两次后断言页头邮箱跟随、续期失效行不可选，失败输出 `CodexUsage account switcher test: FAIL: <项>`。`-click-test` 变体用 CGEvent 在真实弹出的菜单上做真实鼠标点击并断言切换生效（合成事件会移动真实光标，结束时移回原位）。`-menu` 变体真实弹出菜单并按屏幕区域截三张图（`-default`、`-row-highlight`、`-add-highlight`，后两张是真实鼠标悬停）；两者都需要真实 GUI 会话，逐个运行且期间不要移动鼠标或点击，面板被外部点击关掉时以非零码退出。账号行必须是标准菜单项（实测 macOS 27：挂自定义视图后系统不画悬停高亮、真实点击不触发 action）。

面板截图与事件回归

`--visual-preview-content` 配合 `--visual-preview-output=...` 直接缓存 AppKit 内容视图，可在不读取桌面图像的情况下检查文字、卡片和图表。它不包含系统窗口投影及真实桌面材质。默认仍先尝试窗口截图，失败后退回应用内容视图。各 GUI 用例逐个运行。测试窗口高度时仅显示本机用量，避免默认八卡已占满屏幕高度上限。窗口稳定在菜单栏图标下方才记录初始位置，展开和收起都要保持上沿不动。

```bash
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview --visual-preview-output=/tmp/codex-panel.png
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-dark --visual-preview-scroll-end --visual-preview-output=/tmp/codex-panel-bottom.png
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview --visual-preview-events
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-narrow --visual-preview-account-switcher --visual-preview-events
```

`--visual-preview-events` 和 `--visual-preview-hover-test` 使用应用控制关闭的弹窗，仅保留本地事件监听，避免其他应用抢走焦点或外部点击干扰测试。事件回归会主动让出焦点，确认弹窗保持打开，再通过本地事件检查 Esc、窗外点击、重开和刷新。普通预览和正式运行仍使用系统临时弹窗及全局点击监听。

悬停时序回归 `--visual-preview-hover-test` 需要真实 GUI 会话（预览图标会真实出现在菜单栏），逐个运行且运行期间不要移动鼠标：测试先用 `detachTrackingForTesting()` 断开真实 tracking，再以固定几何/指针注入合成驱动状态机；等待步骤经 Timer 调度进入（不能从主队列 dispatch 块内嵌套 `RunLoop.run(until:)`，否则 show/hide 的 asyncAfter 会被饿死，GlmUsage 移植时的实测教训）。失败时输出 `CodexUsage hover test: FAIL <步骤>` 并以非零码退出。

## 文件说明

| 文件 | 说明 |
|---|---|
| `CodexUsage.swift` | 唯一顶层入口，分派命令行模式并进入 AppKit 事件循环 |
| `Sources/AppDelegate.swift` / `MainEvents.swift` / `MenuBar.swift` | 生命周期、刷新、系统事件、定时器与菜单栏 |
| `Sources/CodexAuth.swift` / `AccountSwitcher.swift` / `Fetcher.swift` | 凭据读取和轮换、托管账号与网络请求 |
| `Sources/UsageModels.swift` / `UsageFormatting.swift` / `StorageSupport.swift` / `UsageDiagnostics.swift` | 数据模型、格式化、原子写入和单次诊断 |
| `Sources/UsagePanelController.swift` / `UsagePanelModel.swift` | 面板生命周期、渲染、交互、状态与预览回归 |
| `Sources/PanelComponents.swift` / `QuotaViews.swift` / `PanelSections.swift` / `PanelFooter.swift` | 共享视图、额度、统计分区与页脚 |
| `Sources/AppUpdates.swift` | 更新检查、下载和安装进度、失败处理及子进程脚本 |
| `Sources/TokenScanner.swift` / `ExternalTokenScanner.swift` | Codex 本机会话扫描与外部工具用量扫描 |
| `Sources/OfflineRegression.swift` / `ConcurrencyRegression.swift` | 随应用编译的离线自检，包括主线程事件、并发轮换和重复扫描 |
| `Sources/RefreshScheduling.swift` | 主刷新调度、后台账号请求合并和响应顺序检查 |
| `Sources/ResetRedemptionStore.swift` | 重置卡请求按账号隔离、旧记录迁移及重试保护 |
| `Sources/OfficialUsage.swift` | 账号用量只读请求、账号快照校验和严格解析 |
| `Sources/DailyUsageView.swift` | 日期图表、悬停／键盘查看和工具占比条 |
| `Sources/QuotaCycleHistory.swift` / `QuotaCycleStore.swift` / `QuotaCycleCoordinator.swift` / `QuotaCycleHistoryView.swift` | 额度轮次状态机、隔离存储、异步协调与原生图表 |
| `Sources/PanelVisuals.swift` / `DeltaChip.swift` / `DailyUsageComparison.swift` | 柱形与额度槽几何、环比文字、按日比较与缺失判定 |
| `Sources/PanelPresentation.swift` | 悬停隐私、故障汇总、阅读位置、刷新回执与动效 |
| `Sources/PanelCustomization.swift` | 卡片布局模型（显隐、顺序、折叠状态，JSON 持久化）与原位卡片设置页 |
| `Sources/PanelHover.swift` | 悬停显示状态面板的几何/时序纯逻辑、偏好与开合控制器（移植自 GlmUsage） |
| `Sources/AccountSwitcher.swift` | 账号切换：托管账号凭据存储、App 内 OAuth 登录与 loopback 回调监听、账号菜单行模型与标题排布 |
| `Sources/UsageAttribution.swift` / `UsageComparison.swift` | 来源归属及比较计算 |
| `vendor/zstddeclib.c` | 上游 zstd v1.5.7 单文件解码源，许可见 `vendor/zstd-LICENSE` |
| `vendor/zstd_bridge.c` / `.h` | zstd 解码的 C 桥接层 |
| `build.sh` | 编译、打包和 ad-hoc 签名 |
| `Info.plist` | App Bundle 身份、最低系统版本和菜单栏常驻配置 |
| `scripts/icon_gen.swift` | 图标生成脚本；缺少 icns 时由构建脚本调用 |
| `scripts/update.sh` | 从 Release 下载、校验、暂存、替换并重启应用 |
| `scripts/release.sh` | 创建标签、构建、自检、打包并创建或补全 GitHub Release |
| `tests/script_test.py` | 更新、发布和签名故障的离线回归测试 |
| `tests/ui_refinements_test.py` | 面板视觉原语、数值过渡与卡片布局模型的离线 fixture 回归 |
| `PLAN.md` | 历史任务书，不作为当前规格 |

## 用量与更新的校验边界

「用量情况」的 Codex 会话按 `token_count` 事件的本地日期统计，累计值按同一会话前后差额入账，并按最近一条 `turn_context.payload.model` 归入模型；缺少模型信息的旧记录归为「未知模型」。缺少事件时间的旧记录使用文件名日期。未修改文件复用缓存，活跃明文会话只读取新增内容，压缩归档发生变化时重新解压。

Codex 的 `scan-state-v5.json` 使用最后一个已消费位置前最多 64 字节的 SHA-256 摘要判断文件边界。加载旧 v5 缓存时，把原文字节迁为摘要。明文只登记实际读取的长度，未换行的尾部在下次追加时重读。两类扫描共享采样时间与时区，读取期间发生换日或时区切换会重新排队。源目录不可读且只剩昨天的快照时，今天显示缺失。

外部 JSONL 按文件增量读取，跳过 Proma 的 `result` 和 `modelUsage` 汇总。升级后旧缓存会一次性重读可用的文件，耗时取决于日志量。工具目录链接改指后仅计算当前目标，临时离线保留可归属的历史。Hermes 按累计计数做差，时间未知或计数异常时保留原基准。

Cindy 仅读取 `~/Library/Application Support/CindyGlobal/cindy-*.db` 顶层主库的 `daily_model_usage`。筛选 `agent_kind = 'codex'`，去掉模型名的 `#billing=` 后缀后复用 OpenAI 模型判定。输入等于 `input_tokens + cache_read_tokens + cache_create_tokens`，输出取 `output_tokens`。按表内自然日使用最新整份快照。忽略导入目录、分叉累计、其他引擎和另一套日期口径的 `daily_token_attribution`，避免重复。读取失败时沿用同目录、同时区的近期快照，跨日缺少当日快照时不显示完整的今日合计。

多个主库按设备和 inode 去重，跳过符号链接和常见备份。独立主库各自计入，移走其中一个后按剩余库重算。日表不含请求 ID，手动复制并改名为另一合法主库的文件无法按请求去重。离线自检使用临时 SQLite 库覆盖 WAL、时间窗口、重复扫描、快照替换与故障恢复。

`status.json` 记录与菜单栏同一轮的窗口状态。窗口已到重置时间时，旧的余量记为 `-1`。仅 `lastAttemptAt` 和 `quotaLastSuccess` 推进时，每 5 分钟保留一次心跳。其余内容变化时直接提交，失败重试和写入合并仍由 `StatusSnapshotWriter` 负责。

「模型响应」与「缓存命中」使用同一次扫描中的 `token_usage_record` 逐请求终值，旧文件仅以 `token_count.info.last_token_usage` 整文件回退，不与前一管线叠加。响应耗时按 `task_started`／工具输出到用量记录的边界重建，采用端到端口径；无有效缓存证据时命中率为空。两张卡片复用现有五分钟调度，不新增网络请求、定时器或数据源。

官方用量通过 `GET /backend-api/wham/profiles/me` 只读请求，使用已有认证快照及 `ChatGPT-Account-ID`，查询本身不续期；401 等待额度链路按既有规则处理。请求结果接受前后核对账号身份和凭据，失败保留同账号上次成功值。官方数据及本机扫描随约五分钟调度，鼠标与控件交互只使用缓存。图表及比较遵循[官方客户端稀疏活动桶显示行为](https://github.com/openai/codex/blob/2c502d8b3d382dd609179164f31396d95deee55c/codex-rs/tui/src/analytics/activity_chart.rs)：非空官方日数组范围内缺桶按零，范围外与未知来源不外推；只有当天可归属到所选账号的 Codex 请求才参与估算。估算高于官方当日值或官方缺少今日时，可显示带来源提示的估算。官方追平后使用官方值。归属冲突、托管列表不明或证据过期时停用估算，详见[今日账号用量估算](project/18-account-switcher.md#今日账号用量估算)。缺失范围、空数据或查询过期时显示数据不足。

构建时在专属临时目录生成合法 `main.swift` 并编译 `Sources/`；真实只读能力可通过 `--official-usage-check` 检查，该命令联网，只输出成功或失败类别及日／周比较是否可计算的布尔值，不输出日期、账号或个人用量。

额度周期历史只消费现有 7d 请求中本次有效的数据，以稳定账户身份派生哈希分区；缺少稳定身份时不落盘。首次周期开始时间是推算，提前重置来源未确认，跨观测缺口不补造轮次；窗口变化须下一样本确认，缺口确认关闭的全程零用量窗口不入史、以锚定样本重启。待核对请求从 `pendingResetRedemptionV1` 迁移到按账号隔离的 `pendingResetRedemptionsV2`。网络请求前先保存操作标识，明确结果先写回待处理记录，周期历史确认保存后才清除。恢复已确认结果仅写历史。重置卡 `already_redeemed` 仅确认原请求，单独出现时即使携带原请求时间也不独立生成边界；已有同操作的 `reset` 证据不会被覆盖。无记录时仅显示状态说明，首条记录到达后恢复完整图表。面板内每屏显示 6 轮，初始浏览最近 12 轮，可继续加载更早轮次；预览不创建真实历史仓库。

正式启动时，未保存 `panel.design.v1` 的用户默认进入暖光概览。已保存的经典或暖光选择继续生效，未知字符串回退经典。暖光概览固定显示剩余额度、今日用量和近 30 天趋势，重置卡沿用显隐选择。切换样式和查看概览都不会改写明细布局。

经典版和暖光明细共用本机偏好 `panelCardLayoutV1`，记录八张卡片的显隐与纵向顺序、五张可折叠卡片的开合状态。旧布局的账号趋势卡并入本机用量，以本机卡的位置和折叠偏好为准，只有两卡都隐藏时才继续隐藏。旧布局缺少 `collapsed` 时保留原有显隐与排序，默认收起工具明细、模型响应和缓存命中。空数组表示全部展开。隐藏的卡片仍照常获取数据，页头、页脚、更新提示与凭据恢复区不参与排序。预览与离线回归不读写生产偏好，普通预览仍以经典版为基线，暖光预览使用 `--visual-preview-ember`。

悬停显示状态面板默认开启：驻留 0.2s 自动打开、离开图标+面板组 0.30s 延迟收起、图标-面板间 8pt 桥区计入保持区、边界判定含 maxX/maxY；悬停打开的面板首次点击（含面板内点击）转固定常开（pin），普通常开点击关闭。开关在面板 ⚙ 设置菜单（「悬停自动展开」），切换即时生效；生产写偏好 `panel.hoverOpen.enabled`，预览不读生产偏好也不落盘（基线默认开，开关只翻运行时状态）。悬停打开与点击打开共用 `AppDelegate.openPanel(byHover:)` 的「打开即最新」全路径；面板关闭时 `popoverDidClose` 幂等复位呈现标记并丢弃未决 hover 转换。

开机自启默认开启：无显式关闭记录（偏好键 `launchAtLogin.enabled`）且 LaunchAgent plist 缺失时，真实启动路径自动安装（Translocation 下静默跳过、写失败仅记日志）；显式关闭写偏好阻止下次自动装回。开关在面板 ⚙ 设置菜单（唯一入口，状态源 `model.loginItem`，preview 基线 .on，不触真实文件；底部 checkbox 已移除）；`update.sh` 继续以 plist 存在与否为自启偏好信号，模板由 `AppDelegate.launchAgentPlistContent(label:executablePath:)` 统一生成（self-test 断言其契约）。

菜单栏按实际最宽一行计算宽度，只有过期行绘制告警，不预留第三位数字。额度悬停与键盘聚焦只在当前行替换时间。5 小时和 7 天窗口以各账号原始剩余比例乘完整周期时长，按匀速折算。进度差使用显示的整数余量减去取整后的匀速刻度，负值显示「超前消耗」，正值显示「节余」，相等显示「进度正常」。重置时间只影响参考线和进度差。没有有效参考线时保留原始时间提示。

卡片排序支持把手、标题、留白拖动，位移达到 4 pt 才进入拖动态。放手后按插入线位置一次保存。按 Esc 或拖出列表放手取消，保持显隐与折叠偏好。设置页回归还验证原生鼠标事件、拖动取消以及点击文字切换显隐。

Tibo 事件与 ETag 在主线程按刷新代次一起接收。5 分钟完整刷新中的 200 和有缓存的 304 都会检查提前提醒，失败仅检查过期。预告按事件身份、阶段和分钟级窗口去重，确认按身份和确认依据去重，部分到账升级为原帖确认可再提醒一次。首次成功时静默记录确认历史，此后新确认最多回看 24 小时，已知预告转为确认时兼容缺失确认时间。确认未读保留 24 小时，预告到期撤下，不自动推断已生效。偏好和公共事件去重状态保存在 UserDefaults 的 `tiboAlert.*`，与账号无关。

卡片摘要只展示一个有效预告，优先展示正在进行的窗口，其次展示最近将开始的窗口。到达窗口结束时间或上游已标记过期后，未获确认的预告以灰色时钟和“待确认”进入历史。无结束时间时沿用提醒的截止规则，取窗口开始时刻，只有创建时间时取创建后 24 小时。推算已完成的预告过期后仍按未确认处理。有效预告为空时，折叠态显示“暂无重置预告”，展开态直接展示历史。悬停待确认行可回看原预估时间。

历史将已确认与待确认记录合并，按完整北京时间日期、同日时间倒序排列。待确认取原预估窗口开始时间，缺失时依次回退到结束时间和创建时间。已确认优先采用 `occurredOn`，否则取确认时间或创建时间。收到同类型、同事件或同预告帖的确认后，历史只保留确认。离线回归覆盖跨年、同日、到期边界与关联去重，`--visual-preview-summary-test` 检查折叠、历史计数、排序和原始链接。

依据 [AIHOT OpenAPI](https://aihot.news/openapi-v1.json) 的 `CodexResetEvent`，应用匿名访问 [recent](https://aihot.news/api/v1/codex-resets/recent)，请求声明 gzip。2026-12-19 实测近期 3 条和[完整历史](https://aihot.news/api/v1/codex-resets) 71 条，后者包括 54 条确认、16 条过窗推算和 1 条预告。完整历史仅供核验，应用不轮询它。

| 上游字段 | 处理 |
| --- | --- |
| `announced` 且有有效预告、改期 | 系统通知、铃铛和顶部横幅。时间来自 AIHOT 的 `estimate`，不承诺个人到账时间 |
| `direct_reset` + `confirmed` | 一次系统通知，卡片内绿色勾选。查看可读确认依据，默认不显示铃铛或横幅 |
| `reset_credit` + `confirmed` | 保留系统通知、铃铛和横幅 |
| `confirmationBasis=source_post` | 用 `confirmedAt` 匹配原帖发布时间，只有匹配到 Tibo 的帖子才标为 Tibo 确认 |
| `confirmationBasis=receipt_review` | 只标为部分账号核实到账。优先展示 `occurredOn` 的北京时间日期，不拿收录时间推断到账时间 |
| `presentation.status=likely_completed` 或 `expired_unconfirmed` | 不推断为确认，不发临近提醒 |

预告与确认按同类型的事件 ID 或相同预告帖 ID 关联。确认时撤销旧通知，仍保留无关预告。首次载入不补发历史。公开动态不改写个人额度和重置卡。

菜单栏按实际窗口数排版。单窗口（例如 7D、30D）在 21 pt 高的图像内绘制 2.5 pt 余量条，长度按同一行的剩余百分比计算，左侧铃铛单独占位。过期或无数据时居中显示原有文字，0% 保留底槽。双窗口保留两行。演示包默认选中 Pro 单窗口账号，命令行单账号预览可用 `--visual-preview-tibo --visual-preview-pro` 复现，去掉 `--visual-preview-pro` 可对照双窗口。

`--visual-preview-tibo` 依次注入历史和一条次日 02:00–08:00（北京时间）的预告，普通预览不访问系统通知或生产偏好。与 `--visual-preview-output` 合用时还会生成同名 `.bar.png` 菜单栏图。加 `-test` 的交互用例检查开关、悬停未读、查看定位、隐藏卡片、改期和关闭。测试真实通知仅使用独立演示包，复制新构建的 app，改 Bundle ID 为 `com.local.codex-usage.tibo-preview` 后重新签名。该包从 Finder 或通知启动也始终使用演示数据，系统通知带「模拟」标记。授权状态与正式应用分开，成功提交通知不代表横幅一定可见。

演示包启动时自动模拟预告，12 秒后确认，齿轮菜单可重播或立即确认。命令行用 `--visual-preview-tibo-flow-test` 验证切换、轻提示、查看和发卡确认。截图参数 `--visual-preview-tibo-flow`、`--visual-preview-tibo-flow-confirmed`、`--visual-preview-tibo-flow-receipt`、`--visual-preview-tibo-flow-credit` 分别展示预告、原帖确认、部分到账和发卡确认，均通过正式解析器读取合成数据。

多账号模拟与独立演示包使用同一份夹具。Pro 账号有一张约 6 小时后到期、一张 14 天后到期的卡，Plus 账号无卡。切换时菜单栏、卡片与账号用量联动，Tibo 未读保持不变。以下命令仅使用模拟数据，在 GUI 会话下逐条运行。

```bash
mkdir -p .tmp
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-tibo-multi --visual-preview-output="$PWD/.tmp/pro.png"
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-tibo-multi-plus --visual-preview-narrow --visual-preview-output="$PWD/.tmp/plus.png"
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-tibo-multi-test --visual-preview-narrow
```

`ResetExpiryHint` 按本地截止时间显示 72 小时和 24 小时两档提示。临期系统通知仅在当前账号明细核验成功、卡可用、用卡状态已确定、系统开关和已有授权都允许时投递。后台账号的摘要不包含到期时间。通知按账号、卡 ID 和截止时间的 SHA-256 摘要去重，`resetExpiry.history.v1` 只保存摘要、截止时间和随机通知 ID。失效或切号时撤回已投递通知，保留未过期的去重记录。从通知启动时等首次明细核验成功再定位，临时展示隐藏卡不改布局偏好。分批进入 24 小时时，仅新卡触发推送，内容按当前全部临期卡的总数和最早到期时间合并。演示包只投递模拟 Tibo 通知，离线自检用内存替身验证临期通知和点击，不调用系统通知服务。

齿轮菜单包含布局、背景、悬停展开、悬停隐藏邮箱、重置动态提醒、开机自启、GitHub 仓库及退出。「GitHub 仓库」在退出分隔线上方，用默认浏览器打开 `UpdateCheck.repositoryURL`。隐藏邮箱偏好为 `panel.hoverOpen.hideEmail`，默认开启。悬停打开通常优先展示额度。有更新入口、升级进度或多个板块报错时从第一行展示。直接点击按卡片标识和视口相对位置恢复。固定、刷新或处理提醒保留悬停脱敏状态。点匿名行先进入账号菜单，点「核对账号」只解除当前面板脱敏，后续用卡仍走原确认流程。重置卡与 Tibo 摘要不写入布局偏好。手动刷新立即防重入，超过 200 ms 才显示忙碌状态，50 秒仍有兜底复位。只比较同账号、同窗口的有效读数。手动刷新失败时底部提示保留 5 秒，按板块计数。点击单项定位具体原因，目标隐藏、折叠或多项失败时展开详情，不更改卡片偏好。后台刷新不播放入场动画。

齿轮菜单在「外观与布局」中依次显示面板样式、背景样式、卡片显示与排序。前两行使用标准菜单项和右对齐制表位。名称、当前选项及高亮颜色由 `Sources/PanelSettingsMenu.swift` 提供，子菜单勾选来自各自的偏好。隐私项使用系统缩进，关闭悬停自动展开时只禁用子项，保留勾选。修改这里时分别跑 `--visual-preview-card-settings-test`、`--visual-preview-background-test` 和 `--visual-preview-hover-test`，再弹出原生菜单检查长短选项、浅深色、高亮、勾选和方向键导航。

`--visual-preview-polish-test` 和 `--visual-preview-tibo-test` 将测试面板高度限制在 660 pt 内，确保高分辨率竖屏也能实际滚动。普通预览与正式面板高度不变。

`--visual-preview-polish-test` 验证页头热区、标题点击、快速刷新、失败详情、用卡警告、悬停脱敏及阅读位置。`--visual-preview-summary-test` 覆盖摘要与异常分支。`--visual-preview-events` 还检查日图固定基准、差值、缺失和刷新保留。

普通读取错误保持低调。多个额度窗口或多个板块同时失败时，`presentingFailures(quotaVisible:)` 只在显示副本上收起重复报错，原始原因继续用于详情、悬停说明和手动刷新回执。旧额度标为 `.stale`，不能参与实时比较。Codex 和外部来源的读取问题共用本机用量旁的小图标。新版本、更新失败、用卡待核对、重置卡临期和 Tibo 动态保留原有提示和通知规则。可用 `--visual-preview-states` 配合 `--visual-preview-normal` 或 `--visual-preview-ember --visual-preview-details` 比较两种面板。

可用多账号和周期历史组合验证长列表滚动、悬停和重新打开后的阅读位置。

```bash
./CodexUsage.app/Contents/MacOS/CodexUsage --visual-preview-normal --visual-preview-background=liquidGlass --visual-preview-long --visual-preview-tools --visual-preview-quota-history=25 --visual-preview-quota-accounts --visual-preview-polish-test
```

账号切换（暖光右上角双人图标、经典左上角图标）只改变本应用显示的账号，不改写 `~/.codex/auth.json`。账号来源有两种：Codex CLI 当前登录（沿用 `CodexAuth` 读写与 401 续期）和 App 内登录的托管账号（`ManagedAccountStore`，凭据在 `~/Library/Application Support/CodexUsage/accounts-v1.json`，0600，本应用是唯一写者）。401 续期经 `CredentialStore` 抽象作用于当前账号自己的存储，托管账号的读写与续期不经过 `auth.json`；`invalid_grant` 把托管账号标记为需重新登录。切换沿用 `synchronizeAccount` 的身份与请求代次隔离，旧账号迟到的响应被丢弃；非当前账号摘要由独立队列处理，最多同时查询两个，主刷新不等待它们。通过凭据与身份校验的后台响应复用有效 7 天窗口，按原账号写入独立历史分区，不发布到当前面板。账号行是标准菜单项，摘要用制表位右对齐，度量用 `NSMenu.size` 差值在运行时量得。预览只认注入的账号夹具，没有夹具即空列表，不落到生产读取。口径、存储格式与已知边界见 [18 号文档](project/18-account-switcher.md)。

更新脚本接收已确认的 Release 标签和正在运行的应用路径，校验包身份、构建版本和实际安装版本后仅处理目标进程。离线脚本测试使用临时应用、伪造进程和网络命令，**不能替代真实安装环境中的更新、回滚和面板点击验收**。

更新进程由应用通过 `Process` + `nohup` 启动，输入输出关闭并切到独立临时目录；应用退出后任务继续执行，同时保留 macOS TCC 的责任应用归属。不要改回 `launchctl submit` 启动裸 shell：2026-11-04 的真实故障日志显示其责任进程变成 `/bin/bash`，换包的 `mv` 被拒绝（`Operation not permitted`）。失败日志保留在系统临时目录的 `usage-update-*/log`。

## 发布前必须执行

```bash
git status --short
./build.sh
./CodexUsage.app/Contents/MacOS/CodexUsage --self-test
python3 -m unittest discover -s tests -p '*_test.py'
git ls-files -z -- '*.sh' | xargs -0 -n 1 bash -n
```

确认工作区干净、HEAD 已推送至 `main` 后，再运行：

```bash
scripts/release.sh vX.Y.Z   # 具体版本号发布前确定，只发正式版
```

`release.sh` 会执行构建、二进制自检、签名与资产校验，但**不会自动运行上面的 Python 脚本回归，也不代表真实更新验收已经完成**。完整发布边界见 `docs/project/10-release.md`。

## 已记录的验证证据与限制

- 2026-11-04：24 项脚本测试（23 通过、1 项条件跳过）、构建、签名验证和离线自检通过。另用原生测试应用实际完成 v1.0.11 → v1.0.12 下载、替换、旧进程退出及新进程驻留；未覆盖面板按钮点击。
- 2026-11-06：当前构建的离线自检通过；25 项脚本测试为 24 通过、1 项条件跳过；三个 Shell 脚本语法检查通过。
- 2026-11-10：全仓审查后复验——构建、签名验证和离线自检通过；34 项脚本测试全部通过（移除了本应用不存在的 `--peak-test` 死测试后无跳过项）；三个 Shell 脚本语法检查通过。
- 尚无证据表明所有版本都在 macOS 13、14、15 或干净用户环境完成实机验收。部署目标为 macOS 13 不等同于完成兼容性验证。

面板背景使用 macOS 26+ SDK 构建，运行目标仍为 macOS 13+。`Sources/PanelMaterial.swift` 处理背景渐变、卡片材质与文字配色。液态玻璃在卡片底层使用系统标准玻璃，经典毛玻璃沿用弹窗模糊并减少透色。旧系统上的液态玻璃偏好回退为经典毛玻璃。系统降低透明度时临时使用纯色，不覆盖已选样式。

`--visual-preview-background=` 支持 `solid`、`liquidGlass` 和 `classicMaterial`。`--visual-preview-background-test` 通过菜单切换样式并模拟局部更新，检查卡片尺寸、材质、鼠标穿透、页脚和滚动位置。使用真实窗口预览比较深浅色和不同底色，内容视图缓存不包含完整的系统合成效果。

更新说明来自选中的可安装 Release，确认后才启动更新。`--visual-preview-confirm-test` 也检查切换材质时长说明的滚动位置。

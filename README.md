<div align="center">
  <h1 align="center">CodexUsage</h1>
  <p align="center"><strong>Mac 菜单栏里的 Codex 额度管家</strong> — 一眼看清 5 小时 / 7 天余量、用得快不快、多账号与重置卡</p>
  <p align="center">
    <a href="https://github.com/JUNX7764/Codexusage/releases/latest"><img src="https://img.shields.io/github/v/release/JUNX7764/Codexusage?style=flat-square&label=Release&color=3B7A57" alt="Release"></a>
    <a href="https://github.com/JUNX7764/Codexusage/releases/latest"><img src="https://img.shields.io/badge/macOS-13%2B-555555?style=flat-square" alt="macOS 13+"></a>
    <img src="https://img.shields.io/badge/芯片-Apple%20Silicon%20%26%20Intel-777777?style=flat-square" alt="Universal">
  </p>
  <p align="center">
    <strong><a href="https://github.com/JUNX7764/Codexusage/releases/latest/download/CodexUsage.dmg">下载 CodexUsage.dmg</a></strong> ·
    <a href="https://github.com/JUNX7764/Codexusage/releases/latest">版本说明</a> ·
    <a href="https://github.com/JUNX7764/kimi-usage-menubar">KimiUsage</a> ·
    <a href="https://github.com/JUNX7764/Glmusage">GlmUsage</a>
  </p>
</div>

## 交给 Agent 安装

复制下面整段，直接发给你的 Agent（Claude Code / Codex / Kimi Code 等）即可自动安装：

```text
请帮我在本机 Mac 安装 CodexUsage 最新正式版（只装官方 Release，不要从源码编译）：用 curl 从 https://github.com/JUNX7764/Codexusage/releases/latest/download/CodexUsage.dmg 下载到临时目录并挂载 DMG，把 CodexUsage.app 拷入「应用程序」（若本机已装在 ~/Applications/CodexUsage.app 则原位替换已有副本，保持原名 CodexUsage.app 不改名，确保同一位置只有一份）。拷入前如有旧版在跑，只结束该 App 对应路径的进程；完成后卸载 DMG，用 codesign --verify --deep --strict 校验签名并核对 Bundle ID 为 com.local.codex-usage，再用 open 启动。
此安装包为 ad-hoc 签名、未经 Apple 公证：不要执行关闭 SIP 或全局关闭 Gatekeeper 的命令。若出现 macOS 安全拦截或权限弹窗，请停下交给我本人在「系统设置 → 隐私与安全性」点「仍要打开」或亲自确认，不要替我输密码。启动后确认它是菜单栏常驻工具（Dock 无图标）、进程在运行、菜单栏图标已出现，并告诉我如何切换面板样式、如何添加账号以及在哪里检查更新。全程不要打印或上传任何 token、API Key 或 auth 文件内容。
```

> 安装包说明：默认开启匿名装机统计（不含账号与用量），关闭方法见文末「[隐私与统计](#隐私与统计)」。

<p align="center">
  <img src="docs/images/codex-usage-ember-accounts.png" width="330" alt="暖光面板：多账号余量总览">
  <img src="docs/images/codex-usage-accounts-v2.0.0.png" width="316" alt="经典面板：额度与重置卡">
  <br>
  <sub>默认打开「暖光 · 探索版」，也可在 <strong>⚙ → 面板样式</strong> 一键切回经典版（演示数据）</sub>
</p>

## 手动安装与登录

1. **安装**：打开 DMG，把 **CodexUsage** 拖入「应用程序」并启动。图标只在顶部菜单栏出现，Dock 不显示。
2. **登录额度**：已用 ChatGPT 账号登录 Codex CLI 会直接显示额度。要加账号：暖光版点右上角双人图标、经典版点左上角邮箱，选 **添加账号…** 在浏览器登录。API Key 不能代替 ChatGPT 订阅。
3. **切换账号**：点账号简称或账号标签即可切换重置卡、官方用量与周期回顾；**只改本应用显示，不改 Codex CLI 的登录状态**。开机自启默认开启，可在 ⚙ 菜单关闭。

## 菜单栏怎么看：颜色看快慢，⚠ 看新旧

百分比数字按「比匀速参考慢还是快」分六档变色（`d = 实际剩余% − 匀速应有剩余%`，取整后的整数百分点）：

<p align="center">
  <img src="docs/images/menubar-color-scale.png" width="980" alt="菜单栏六档速度配色：青 >15、绿 5～15、白 0～5、黄 -5～-1、橙 -15～-6、红 <-15">
</p>

| 菜单栏元素 | 代表什么 |
| --- | --- |
| `5H` / `7D` | 5 小时与 7 天窗口剩余百分比。仅单窗口（如 Prolite 只有 7D，或 Free 只有 30D）时只显示那一行。 |
| 底部细条 | 仅单行模式显示，**长度 = 剩余比例**，颜色与数字同档；`0%` 为空槽。 |
| 橙色 `⚠` | 报错、数据过期、已到重置时间、无数值或算不出参考线。**有旧值时保留采样时刻速度色**，加 `⚠` 说明数据新旧；到点显示浅灰 `--` 并隐藏细条。 |
| 无 `⚠` 的白字 | 严格代表新鲜、无报错的常规状态（`0 ≤ d ≤ 5`）。新鲜用完 `0%` 强制红色。 |
| 面板竖线与圆点 | 面板里竖线是匀速参考线（4 点分 5 段对应 5H、6 点分 7 段对应 7D）。悬停或点按可看节余/超前差值和折合时长。 |

- **刷新时机**：额度与统计约每 5 分钟自动刷新；打开面板、切换账号或按 `⌘R` 立即刷新。悬停菜单栏图标可查看各项最后成功时间。
- **为什么有时只显示 7D 或 30D**：窗口取决于套餐与接口返回。只有 30D 等其他窗口时单显该窗口，规则同上。

## 核心功能速查

| 想做什么 | 怎么做 |
| --- | --- |
| 看本机与单账号趋势 | 面板「本机用量」按这台 Mac 汇总；点右上角「账号趋势」切到当前账号官方统计与本机估算。 |
| 对比两天或两轮 | 在趋势图点一天固定基准，再指向另一天看差值；「额度周期回顾」同样支持比较两轮已用比例。 |
| 看各工具与模型 | 明细页查看 Codex、Proma、Claude Code、Hermes 等来源占比、模型速度与缓存命中率（详见[兼容矩阵](docs/project/14-compatibility-matrix.md)）。 |
| 调整卡片布局 | **⚙ → 卡片显示与排序…**，拖动或点箭头排序；工具/响应/缓存卡默认收起，标题可展开。 |
| 背景与辅助体验 | **⚙ → 背景样式** 切换纯色 / 经典毛玻璃 / 液态玻璃（macOS 26+）；遵循系统降低透明度与减少动态效果。 |
| 接收 Tibo 重置动态 | 默认推送预告、改期与发卡确认，菜单栏左侧蓝铃铛表示未读；**⚙ → 重置动态提醒** 可开关或设提前 1 小时。 |
| 多账号规则 | 顶部最多展示 3 个账号，同名用邮箱域名或编号后四位区分（详见[账号切换说明](docs/project/18-account-switcher.md)）。 |

> **额度按账号，本机 Token 按设备**：切换账号后，本机统计仍可能包含其他账号和 API 调用，不能用它推算单个账号的剩余额度。

## 重置卡与用卡安全

可用重置卡到期前 **72 小时**标橙，最后 **24 小时**标红；临期多张或待核对时自动展开。系统通知开启时，最后 24 小时首次核对成功会发一次合并提醒。

> [!WARNING]
> **用卡不可撤销，先核对账号。** 用卡成功会立即消耗一张卡重置额度。若显示「使用结果不确定 / 待核对」，**不要重新发请求**，切回原账号点「核对上次使用」确认结果。

## 常见问题

- **提示「无法验证开发者」？** 安装包使用 ad-hoc 签名、未经 Apple 公证。请先确认文件来自本仓库[官方发布页](https://github.com/JUNX7764/Codexusage/releases/latest)，再按 [Apple 官方说明](https://support.apple.com/zh-cn/102445) 在「系统设置 → 隐私与安全性」选择「仍要打开」。若提示已损坏或含恶意软件，请勿打开。
- **额度没显示或刷新失败？** 按 `⌘R` 重试并看最后成功时间。确认用的是 ChatGPT 订阅登录而非 API Key；提示「需重新登录」时在账号菜单重新授权，或在 Codex CLI 中重新登录。
- **想关闭更新提示里的弹窗？** 新版本只会显示「新版本可用，点击更新」按钮，点击先看说明，确认后才下载安装；进度在原位置展示，不会打断操作。

## 隐私与统计

- **本地处理**：会话与用量统计在 Mac 本地处理，不上传到开发者服务器。查询额度连接 OpenAI，重置动态连接 AIHOT，检查更新连接 GitHub。
- **凭据存放**：Codex CLI 读取 `~/.codex/auth.json`（凭据失效时可能续期并写回）；App 内添加的账号独立保存在 `~/Library/Application Support/CodexUsage/accounts-v1.json`（仅本人可读写），不写回 CLI 文件，可在账号菜单移除。
- **匿名装机统计**：默认开启。每天首次启动及确认更新时，向 `junx7764.pythonanywhere.com` 发送随机安装 ID、应用标识、事件类型和版本号，**不含账号、用量、文件路径或硬件信息**（[统计源码](Sources/AnonymousStats.swift)）。
- **关闭匿名统计**：退出应用后在终端执行以下命令，再重新启动（恢复改为 `true`）：

```sh
defaults write com.local.codex-usage anonStatsEnabled -bool false
```

---

[CHANGELOG](CHANGELOG.md) · [开发说明](docs/DEVELOPMENT.md) · [MIT License](LICENSE) · 同系列工具：[KimiUsage](https://github.com/JUNX7764/kimi-usage-menubar) · [GlmUsage](https://github.com/JUNX7764/Glmusage)

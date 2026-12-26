# 项目约定

## 项目与入口

- CodexUsage 是 macOS 13+、universal 双架构（Apple Silicon + Intel）的原生 AppKit 菜单栏应用，不使用 Swift Package。`CodexUsage.swift` 只保留启动与命令行分派。`build.sh` 将它复制为唯一的 `main.swift`，与 `Sources/*.swift` 一同编译。
- `Sources/AppDelegate.swift` 管理生命周期和刷新，`MainEvents.swift` 负责主线程事件，`UsagePanelController.swift` 管理 Popover，`MenuBar.swift` 绘制菜单栏，`AppUpdates.swift` 检查更新并跟踪安装进度。`CodexAuth.swift` 与 `Fetcher.swift` 负责凭据和网络请求，`AccountSwitcher.swift` 管理托管账号存储、App 内登录与账号菜单行。
- `Sources/QuotaCycleHistory*.swift`、`QuotaCycleStore.swift` 和 `QuotaCycleCoordinator.swift` 分别负责轮次模型、图表、存储与协调。`Sources/TokenScanner.swift`、`Sources/ExternalTokenScanner.swift` 和 `Sources/OfflineRegression.swift` 分别负责 Codex 扫描、外部工具扫描和离线自检。`vendor/zstd_bridge.c` 引入内置 zstd 解码，`Info.plist` 定义 Bundle 身份与菜单栏常驻属性。
- 用户说明以 `README.md` 为入口；构建、自检和权限经验见 `docs/DEVELOPMENT.md`，当前架构、维护与发布约定见 `docs/project/`。`PLAN.md`、`VISUAL_OPTIMIZATION_PLAN.md` 和 `docs/features/` 为历史记录，判断当前行为时须核对源码与测试。
- 主体按「用量进度 → 重置卡 → Tibo → 用量情况 → 用量简析 → 额度周期回顾 → 工具明细 → 模型响应 → 缓存命中」排列，九个板块各自使用独立原生卡片；卡片间距与内边距均为 8pt，保留现有原生字体层级，不额外压缩行高。统计板块之间不添加分隔线，页头／页脚分隔线沿用原样式；基础视觉约定见 `docs/project/11-usage-insights-prd.md`，周期口径见 `docs/project/17-quota-cycle-history.md`。

## 构建与验证

- `./build.sh` 编译 arm64 + x86_64 universal 双架构（部署目标 macOS 13.0），重建项目内 `CodexUsage.app` 并执行 ad-hoc 签名验证；会替换现有构建产物，纯审查可将编译输出隔离到会话工作台。
- `./CodexUsage.app/Contents/MacOS/CodexUsage --self-test` 为离线自检，使用临时目录和假凭据。`python3 -m unittest discover -s tests -p '*_test.py'` 包含轮次模型与 PATH mock 的更新、发布及构建故障回归，不等同于真实安装验收。
- `git ls-files -z -- '*.sh' | xargs -0 -n 1 bash -n` 逐个检查 Shell 语法。`--visual-preview*` 使用固定假数据，真实原生交互需另外验证，不能用源码检查替代。
- `--once` 会读取真实登录态、扫描本机会话并联网，不是离线测试。`scripts/update.sh` 会替换应用并处理目标进程，`scripts/release.sh` 会推送 tag 和发布 GitHub Release；普通审查不得直接运行这些真实操作。

## 数据与安全边界

- `~/.codex/auth.json` 中认证字段不得输出到日志、状态文件、报告或提交；仅在额度返回 401 且满足冷却条件时执行 OAuth 续期并原子合并写回。更改此链路必须保留账户隔离、凭据轮换检查和仅所有者访问的文件权限。
- 账号切换只改变本应用显示的账号，不得改写 `~/.codex/auth.json`。App 内登录的托管账号凭据只存 `~/Library/Application Support/CodexUsage/accounts-v1.json`（0600、目录 0700，本应用是唯一写者），其读写与续期不经过 `auth.json`；Codex 的 refresh token 是一次性轮换的，不得复制 `auth.json` 或替 Codex CLI 续期其账号。预览与离线回归不读生产账号存储。口径见 `docs/project/18-account-switcher.md`。
- Token 统计读取本机 Codex JSONL / zstd 归档，以及 Proma、Claude Code JSONL 和 Hermes SQLite；原始来源只读，缓存与诊断状态位于 `~/Library/Application Support/CodexUsage`。测试须注入临时根目录和缓存路径，避免接触真实会话与凭据。
- 更新/发布身份必须保持一致：仓库 `JUNX7764/Codexusage`、Bundle/LaunchAgent `com.local.codex-usage`、应用 `CodexUsage.app`。修改需覆盖下载校验、版本拒绝降级、进程定位和故障回滚测试。

<!-- proma:memory:start -->
## 记忆维护

- 项目记忆索引：[MEMORY.md](</Users/Chester/.proma/agent-workspaces/codexusage/memory/MEMORY.md>)；详细主题按索引按需读取，新增、移动、归档主题时同步索引。
- 全局用户画像：[user_profile.md](</Users/Chester/.proma/memory/user_profile.md>)，跨项目共享；项目专题按索引按需读取；面板留白和分隔线偏好见 [native-panel-layout.md](</Users/Chester/.proma/agent-workspaces/codexusage/memory/native-panel-layout.md>)，旧分隔线偏好服从当前独立卡片约束。
- 在任务中及时修订已确认的偏好、经验和决策，保留来源、适用范围和核验日期；不把临时任务进度写成永久偏好。超过一周的阶段性要求结合本轮证据复查；到期或被替代的内容移出有效入口并可恢复地归档。读取不等于核验，不编造用户事实。
<!-- proma:memory:end -->

import Foundation
import os
import SQLite3
import Darwin

// MARK: - 外部用量（OpenAI 模型 · 非 Codex CLI，本地扫描）
//
// 统计 Codex CLI 之外消费 OpenAI 系模型的 token：
//   1) Claude SDK 风格 JSONL：Proma agent-sessions（2026-10 实测与 Token Monitor
//      的 proma 来源一致，今日 sol 逐分位对账吻合；sdk-config/sessions 为并行双写
//      的运行时细粒度日志——重会话多记 ~30% 子请求/续写调用，取口径一致性、不扫；
//      其 08-26 前的独有历史在 30 天窗口外，无损失）+ sdk-config/projects（最早一代）
//      + ~/.claude/projects（Claude Code 本机，可经 ccswitch/Proma 接 OpenAI 模型）。
//      逐条 assistant 行 message.usage 计入；Proma result 行的 modelUsage/顶层 usage
//      是全会话累计汇总，跳过避免双算。甄别只看 model 字段（isOpenAIModel）。
//   2) hermes：~/.hermes/state.db 的 session_model_usage 是 (session,model,…) 级
//      累计行，只读查询后与持久化快照做差，delta 按行 last_seen 归日；首次运行把
//      存量累计值归入各自 last_seen 当天（自动回填近 30 天窗口）。
//   3) Nowledge Mem：只读独立模型计量账本，按调用发生时的模型及来源识别，避免重复扫 Codex 会话。
//   4) Cindy：只读 Codex 引擎的本地日表，整份替换。导入的历史会话和归档均不再扫描。
// 增量策略与 TokenScanner 同思路：offset 记已消费字节、未变化文件只 stat、追加只读
// 新增字节、只消费到最后一个完整换行；31 天外日聚合清理；~/.proma、~/.claude、
// ~/.hermes 全程只读，绝不写入。

enum ExternalTokenScanner {
    struct Stats {
        var input = 0.0
        var output = 0.0
        var total: Double { input + output }
        var models: [String: ModelTokenUsage] = [:]
    }
    struct Result {
        var today = Stats()
        var seven = Stats()
        var thirty = Stats()
        /// 已安装来源不可读时置错；未安装任何来源不算失败。
        var error: String?
        var isPartial = false
        var tools: [String: [Stats]] = [:]
        var sourceStatus: [String: UsageSourceStatus] = [:]
        /// 今日、近 7 天、近 30 天内，账本中没有 Token 数或缺少模型的调用数。
        /// 无法将这些调用归属到具体模型，因此只显示缺数提示。
        var nowledgeUnreportedCalls: [Int64]?
        var nowledgeSampleDay: String?
        var cindySampleDay: String?
        var dailyTotals: [String: Double] = [:]

        func hasSample(on day: String) -> Bool {
            error == nil || isPartial || dailyTotals[day] != nil
        }
    }

    /// 按文件增量扫描状态：offset 为已消费字节数，days 为按日聚合 [input, output]
    struct FileState: Codable, Equatable {
        // 符号链接目标暂时离线时，仍能把已确认的日桶归回原工具。
        var sourceRoot: String?
        var offset: UInt64 = 0
        var mtime: Double?
        var device: UInt64?
        var inode: UInt64?
        var boundary: UInt64?
        var days: [String: [Double]] = [:]
        var daysByModel: [String: [String: [Double]]] = [:]
    }
    /// hermes 快照：rows 存上次各累计行的值，days 存按 last_seen 归日的差分历史
    struct HermesState: Codable, Equatable {
        var rows: [String: [Double]] = [:]
        var days: [String: [Double]] = [:]
        var daysByModel: [String: [String: [Double]]] = [:]
    }
    struct State: Codable, Equatable {
        var files: [String: FileState] = [:]
        var fileTimeZone: String?
        var fileUsageRevision: Int?
        var hermes: HermesState?
        // root/Hermes 最近一次成功观测时间：来源消失后在 31 天保留窗内报 failed（沿用缓存值），
        // 超窗视为已移除（absent），卸载来源不再永久失败
        var knownRoots: [String: Date]?
        var knownHermes: Date?
        var nowledge: NowledgeUsageReader.State?
        var cindy: CindyUsageReader.State?
    }

    static let fileRoots = [
        // Proma 只扫 agent-sessions：与 Token Monitor 的 proma 来源一致（对账基准）；
        // sdk-config/sessions 是同一批会话更细粒度的运行时双写（重会话多记子请求/
        // 续写调用），两者都扫会双算、只扫 sdk 会与 Token Monitor 对不上
        NSHomeDirectory() + "/.proma/agent-sessions",
        NSHomeDirectory() + "/.proma/sdk-config/projects",
        NSHomeDirectory() + "/.claude/projects",
    ]
    static let hermesDBPath = NSHomeDirectory() + "/.hermes/state.db"
    // 文件名带版本号：口径/来源变更后弃用旧缓存强制重建（v2 目录去重、v3 含 cache、
    // v4 proma 源切 agent-sessions 对齐 Token Monitor、v5 增加模型维度）
    static let defaultStatePath = NSHomeDirectory()
        + "/Library/Application Support/CodexUsage/external-scan-state-v6.json"

    private static let usageNeedle = Data("\"usage\"".utf8)

    private struct FileFingerprint: Equatable {
        let sec: Int
        let nsec: Int
        let size: Int64
        let inode: UInt64
    }
    private struct CachedState {
        let fingerprint: FileFingerprint
        let state: State
    }
    // 与 TokenScanner.scan 同款互斥：状态读改写不是原子的，防止未来调用方并发进入
    private static let stateCache = OSAllocatedUnfairLock(initialState: [String: CachedState]())

    // 只关心近 30 天窗口，日聚合保留 31 天余量
    private static let retainSeconds: TimeInterval = 31 * 86400

    static var dayFmt: DateFormatter { LocalScanDay.formatter(in: .current) }

    private static func fingerprint(at path: String) -> FileFingerprint? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return FileFingerprint(
            sec: Int(st.st_mtimespec.tv_sec),
            nsec: Int(st.st_mtimespec.tv_nsec),
            size: Int64(st.st_size),
            inode: UInt64(st.st_ino)
        )
    }

    private static func mtimeFromStat(_ st: stat) -> Double {
        Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
    }

    /// 甄别 OpenAI 系模型（只看 model 字符串，本机外部工具实测值见 --self-test）：
    /// gpt*（gpt-5.6-sol / gpt-6.1-sol / gpt2）、codex*、chatgpt*（chatgpt-4o-latest）、
    /// o+数字（o1 / o3 / o4-mini）。非 OpenAI（glm/k3/mimo/claude/qwen/deepseek/ark…）
    /// 与缺失 model 一律不计——外部工具混接多家 API，宁可漏记不可错记。
    static func isOpenAIModel(_ model: String?) -> Bool {
        guard let m = model?.lowercased(), !m.isEmpty else { return false }
        if m.hasPrefix("gpt") || m.hasPrefix("codex") || m.hasPrefix("chatgpt") { return true }
        guard m.hasPrefix("o"), m.count > 1 else { return false }
        return m[m.index(after: m.startIndex)].isNumber
    }

    /// 全量刷新入口（GUI 每 5 分钟与 token 统计同周期调用；--once 单次）。
    /// 独立账本由生产入口显式提供，--self-test 用临时目录做封闭回归。
    static func scan(roots: [String] = fileRoots,
                     hermesDB: String? = hermesDBPath,
                     statePath: String = defaultStatePath,
                     now: Date = Date(),
                     hermesFailAfterRows: Int? = nil,
                     legacyStatePath: String? = nil,
                     nowledgeSource: NowledgeUsageReader.Source? = nil,
                     cindySource: CindyUsageReader.Source? = nil,
                     timeZone: TimeZone = .current) -> Result {
        stateCache.withLock { cached in
            scanLocked(roots: roots, hermesDB: hermesDB, statePath: statePath, now: now,
                       hermesFailAfterRows: hermesFailAfterRows, legacyStatePath: legacyStatePath,
                       nowledgeSource: nowledgeSource, cindySource: cindySource, timeZone: timeZone, stateCache: &cached)
        }
    }

    private static func scanLocked(roots: [String], hermesDB: String?, statePath: String, now: Date,
                                   hermesFailAfterRows: Int?, legacyStatePath: String?,
                                   nowledgeSource: NowledgeUsageReader.Source?, cindySource: CindyUsageReader.Source?,
                                   timeZone: TimeZone,
                                   stateCache: inout [String: CachedState]) -> Result {
        var pathCache: [String: String] = [:]
        let legacyPath = legacyStatePath ?? (statePath == defaultStatePath ? statePath.replacingOccurrences(of: "-v6.json", with: "-v5.json") : nil)
        let stateExists = FileManager.default.fileExists(atPath: statePath)
        let legacyExists = legacyPath.map { FileManager.default.fileExists(atPath: $0) } ?? false
        let legacyIsNewer: Bool = {
            guard let legacyPath = legacyPath,
                  let oldDate = (try? FileManager.default.attributesOfItem(atPath: legacyPath)[.modificationDate]) as? Date else { return false }
            guard let newDate = (try? FileManager.default.attributesOfItem(atPath: statePath)[.modificationDate]) as? Date else { return true }
            return oldDate > newDate
        }()
        var usedLegacy = false
        var primaryCorrupt = false
        var st: State
        if legacyIsNewer, let lp = legacyPath {
            if let decoded = loadStateDecoded(at: lp, stateCache: &stateCache) {
                st = decoded
                usedLegacy = true
            } else if let decoded = loadStateDecoded(at: statePath, stateCache: &stateCache) {
                st = decoded
            } else {
                primaryCorrupt = stateExists
                st = State()
            }
        } else {
            if let decoded = loadStateDecoded(at: statePath, stateCache: &stateCache) {
                st = decoded
            } else {
                primaryCorrupt = stateExists
                if let lp = legacyPath, let decoded = loadStateDecoded(at: lp, stateCache: &stateCache) {
                    st = decoded
                    usedLegacy = true
                } else {
                    st = State()
                }
            }
        }
        let original = st
        // 仅重建可重放的 JSONL。Hermes 累计基线和历史差分不可重建；Nowledge 自行校验时区。
        if let zone = st.fileTimeZone, zone != timeZone.identifier {
            st.files.removeAll()
        } else if usedLegacy || st.fileTimeZone == nil || st.fileUsageRevision != 2 {
            // 旧日桶可能混进 result 汇总。仅重放可读的 JSONL，保留离线目录及 Hermes 的差分历史。
            for key in st.files.keys {
                st.files[key]?.device = nil; st.files[key]?.inode = nil; st.files[key]?.boundary = nil
            }
        }
        st.fileTimeZone = timeZone.identifier
        st.fileUsageRevision = 2
        // Collapse old aliases before aggregation; keep the most advanced snapshot.
        var canonicalFiles: [String: FileState] = [:]
        for (path, entry) in st.files {
            let key = realPath(path, cache: &pathCache)
            if canonicalFiles[key] == nil || entry.offset > canonicalFiles[key]!.offset { canonicalFiles[key] = entry }
        }
        st.files = canonicalFiles
        let df = LocalScanDay.formatter(in: timeZone)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let cutoff = calendar.date(byAdding: .day, value: -31, to: now) ?? now.addingTimeInterval(-retainSeconds)
        let cutoffKey = df.string(from: cutoff)
        let maxKeepKey = df.string(from: calendar.date(byAdding: .day, value: 1, to: now) ?? now.addingTimeInterval(86400))
        for key in st.files.keys {
            guard var file = st.files[key] else { continue }
            file.days = file.days.filter { $0.key >= cutoffKey && $0.key <= maxKeepKey }
            file.daysByModel = file.daysByModel.filter { $0.key >= cutoffKey && $0.key <= maxKeepKey }
            st.files[key] = file
        }
        if var hermes = st.hermes {
            hermes.days = hermes.days.filter { $0.key >= cutoffKey && $0.key <= maxKeepKey }
            hermes.daysByModel = hermes.daysByModel.filter { $0.key >= cutoffKey && $0.key <= maxKeepKey }
            st.hermes = hermes
        }
        let canonicalRoots = roots.map { stableRootPath($0, cache: &pathCache) }
        let rootStatus = scanFiles(roots: roots, now: now, cutoff: cutoff, cutoffKey: cutoffKey, maxKeepKey: maxKeepKey,
                                   formatter: df, pathCache: &pathCache, into: &st)
        var hermesOK: Bool?   // nil = 未安装（state.db 不存在），不算失败
        if let db = hermesDB, FileManager.default.fileExists(atPath: db) {
            hermesOK = scanHermes(path: db, cutoffKey: cutoffKey, maxKeepKey: maxKeepKey,
                                  formatter: df, into: &st, failAfterRows: hermesFailAfterRows)
        }
        var nowledgeStatus: UsageSourceStatus = .absent
        var nowledge: NowledgeUsageReader.State?
        if let nowledgeSource {
            (nowledge, nowledgeStatus) = NowledgeUsageReader.scan(nowledgeSource, previous: st.nowledge,
                                                                now: now, calendar: calendar)
            if nowledgeStatus != .failed || nowledge != nil { st.nowledge = nowledge }
        }
        var cindyStatus: UsageSourceStatus = .absent
        var cindy: CindyUsageReader.State?
        if let cindySource {
            (cindy, cindyStatus) = CindyUsageReader.scan(cindySource, previous: st.cindy, now: now, calendar: calendar)
            if cindyStatus != .failed || cindy != nil { st.cindy = cindy }
        }
        // 同一份文件集合同时供总量与工具明细使用。目录改指新位置后，旧目标的
        // 缓存不得再计入。暂不可读的目录仍沿用其已确认快照。
        let sourceNames = ["Proma", "Proma", "Claude Code"]
        var parts: [String: State] = [:]
        for (path, state) in st.files {
            guard let owner = UsageAttribution.owner(path: path, roots: canonicalRoots)
                    ?? state.sourceRoot.flatMap({ roots.firstIndex(of: $0) }) else {
                st.files.removeValue(forKey: path)
                continue
            }
            let name = owner < sourceNames.count ? sourceNames[owner] : "Other"
            parts[name, default: State()].files[path] = state
        }
        var r = buckets(st, now: now, formatter: df, nowledge: nowledge, cindy: cindy)
        for (name, part) in parts {
            let values = buckets(part, now: now, formatter: df)
            r.tools[name] = [values.today, values.seven, values.thirty]
        }
        var anyRootReadable = false
        for (index, root) in roots.enumerated() {
            let name = index < sourceNames.count ? sourceNames[index] : "Other"
            var status = rootStatus[root] ?? .absent
            let stable = canonicalRoots[index]
            if status == .absent {
                // 曾见过的 root 消失 → 保留窗内报 failed（缓存值继续沿用）；超窗视为已移除。
                // 近期日数据的缓存文件同样作为「曾见过」佐证（knownRoots 缺失时的兜底）
                let seenAt = st.knownRoots?[stable] ?? st.knownRoots?[root]
                let hasRecentFiles = st.files.contains(where: { $0.key.hasPrefix(stable + "/") && !$0.value.days.isEmpty })
                if seenAt.map({ $0 >= cutoff }) == true || hasRecentFiles { status = .failed }
            }
            if status == .available {
                anyRootReadable = true
                // 仅在缺失或距上次观测满 24h 时更新时间戳，避免每 5 分钟空扫重写双状态文件
                var known = st.knownRoots ?? [:]
                if known[stable].map({ now.timeIntervalSince($0) >= 86400 }) ?? true {
                    known[stable] = now
                }
                // 原始形式同写：root 指向可卸载目标（NAS/iCloud 符号链接）时，目标消失后
                // realpath 链断裂，stable 只能还原到链接自身路径，须用原始键命中
                if known[root].map({ now.timeIntervalSince($0) >= 86400 }) ?? true {
                    known[root] = now
                }
                st.knownRoots = known
            }
            let oldStatus = r.sourceStatus[name]
            if status == .failed || oldStatus == .failed { r.sourceStatus[name] = .failed }
            else if status == .available || oldStatus == .available { r.sourceStatus[name] = .available }
            else { r.sourceStatus[name] = .absent }
            if r.tools[name] == nil, status == .available { r.tools[name] = [Stats(), Stats(), Stats()] }
        }
        if let hermes = st.hermes {
            var part = State(); part.hermes = hermes
            let values = buckets(part, now: now, formatter: df)
            r.tools["Hermes"] = [values.today, values.seven, values.thirty]
        }
        if hermesOK == true {
            if st.knownHermes.map({ now.timeIntervalSince($0) >= 86400 }) ?? true {
                st.knownHermes = now
            }
        }
        // db 当前失败 → failed；db 消失 → 保留窗内报 failed，超窗视为已移除（同 root 规则）。
        // st.hermes != nil 不参与判定：首次扫入空结构后永真，起不到「曾见过」的限定作用
        r.sourceStatus["Hermes"] = hermesOK == true ? .available : (hermesOK == false ? .failed
            : (hermesDB != nil && (st.knownHermes ?? .distantPast) >= cutoff ? .failed : .absent))
        if nowledgeSource != nil { r.sourceStatus[NowledgeUsageReader.name] = nowledgeStatus }
        if let nowledge {
            let values = buckets(State(), now: now, formatter: df, nowledge: nowledge)
            r.tools[NowledgeUsageReader.name] = [values.today, values.seven, values.thirty]
            r.nowledgeSampleDay = nowledge.sampleDay
        }
        if cindySource != nil { r.sourceStatus[CindyUsageReader.name] = cindyStatus }
        if let cindy {
            let values = buckets(State(), now: now, formatter: df, cindy: cindy)
            r.tools[CindyUsageReader.name] = [values.today, values.seven, values.thirty]
            r.cindySampleDay = cindy.sampleDay
        }
        let failed = r.sourceStatus.values.contains(.failed)
        if failed {
            // 同一来源可挂多个 root（Proma 两条目录）：名字级状态任一失败即 degraded；
            // 但只要有可读 root（数据已在 r.buckets）或 Hermes 可读就不算「均不可读」，
            // 名字级 contains(.available) 会被同名后写 root 覆盖，不能作为部分可读依据
            r.isPartial = anyRootReadable || hermesOK == true || nowledgeStatus == .available || cindyStatus == .available
            r.error = r.isPartial ? "部分外部来源不可读" : "外部用量来源均不可读"
        }
        if st != original || !stateExists || usedLegacy || primaryCorrupt {
            // 绝不用空重置状态覆写已存在的 v5 回滚快照
            let preserveLegacy = primaryCorrupt && !usedLegacy && legacyExists
            if let lp = legacyPath, !preserveLegacy {
                if saveState(st, at: lp, stateCache: &stateCache) {
                    _ = saveState(st, at: statePath, stateCache: &stateCache)
                }
            } else {
                _ = saveState(st, at: statePath, stateCache: &stateCache)
            }
        }
        return r
    }

    /// realpath(3) 解析结果；路径不存在时返回 nil
    private static func resolvedPath(_ p: String) -> String? {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(p, &buf) != nil else { return nil }
        return buf.withUnsafeBytes { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    /// 全解析符号链接的绝对路径（单次扫描内缓存）；路径不存在时原样返回
    private static func realPath(_ p: String, cache: inout [String: String]) -> String {
        if let hit = cache[p] { return hit }
        let resolved = resolvedPath(p) ?? p
        cache[p] = resolved
        return resolved
    }

    /// root 级归一化：realpath(3) 对不存在的路径返回 NULL，消失的 root 会从
    /// /private/var/... 漂回 /var/...，与 knownRoots / files 里已解析的键失配，
    /// 已观测来源被误判成从未安装。解析最长已存在祖先再拼回剩余分量，
    /// 使同一路径在存在与消失两个时刻归一到同一形式。
    private static func stableRootPath(_ p: String, cache: inout [String: String]) -> String {
        if let hit = cache["stable:" + p] { return hit }
        if let resolved = resolvedPath(p) {
            cache["stable:" + p] = resolved
            cache[p] = resolved
            return resolved
        }
        var dir = (p as NSString).deletingLastPathComponent
        var missing = [(p as NSString).lastPathComponent]
        while !dir.isEmpty && dir != "/" {
            if let resolved = resolvedPath(dir) {
                let result = resolved + "/" + missing.reversed().joined(separator: "/")
                cache["stable:" + p] = result
                return result
            }
            missing.append((dir as NSString).lastPathComponent)
            dir = (dir as NSString).deletingLastPathComponent
        }
        cache["stable:" + p] = p
        return p
    }

    /// 增量扫描 roots 下的 jsonl：未变化文件只 stat，追加文件只读新增字节；
    /// 已被删除的文件从状态中剔除（枚举失败的 root 不动，避免目录临时不可用时误清）。
    /// 返回每个目录的读取状态，调用方再结合历史区分未安装和暂时离线。
    private static func scanFiles(roots: [String], now: Date, cutoff: Date, cutoffKey: String, maxKeepKey: String,
                                  formatter: DateFormatter, pathCache: inout [String: String],
                                  into st: inout State) -> [String: UsageSourceStatus] {
        var seen: [String: String] = [:]
        var enumedRoots: [String] = []
        var status: [String: UsageSourceStatus] = [:]

        for root in roots {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: root, isDirectory: &isDir) else { status[root] = .absent; continue }
            status[root] = .failed
            // 不是目录（异常）或枚举失败都算该 root 不可读；未枚举成功不入 enumedRoots
            var rootFailed = false
            // 枚举走解析后的真实路径：enumerator 拒绝把根级符号链接本身当目录打开
            // （ENOTDIR），指向 NAS/iCloud 的符号链接 root 会被误标 failed；
            // /var 层级 root 的行为不变（枚举器本就产出 realpath 形式路径）
            let resolvedRoot = realPath(root, cache: &pathCache)
            guard isDir.boolValue, let enumerator = FileManager.default.enumerator(
                at: URL(fileURLWithPath: resolvedRoot),
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles], errorHandler: { _, _ in rootFailed = true; return true })
            else { continue }
            // 枚举器产出的 url.path 是 realpath 形式（/var → /private/var，URL 的
            // resolvingSymlinksInPath 不解析根级符号链接），前缀清理必须同口径，
            // 否则永不匹配、已删文件清不掉
            enumedRoots.append(resolvedRoot)

            for case let url as URL in enumerator where url.pathExtension == "jsonl" {
                let path = realPath(url.path, cache: &pathCache)
                guard seen[path] == nil else { continue }
                seen[path] = root
                var pathStat = stat()
                guard stat(path, &pathStat) == 0 else { rootFailed = true; continue }
                // 仅处理普通文件，避免 FIFO/socket 等特殊文件阻塞 open
                guard (pathStat.st_mode & S_IFMT) == S_IFREG else { continue }
                let sizeU = UInt64(max(0, pathStat.st_size))
                let mtimeU = mtimeFromStat(pathStat)
                let statDev = UInt64(bitPattern: Int64(pathStat.st_dev))
                let statIno = UInt64(pathStat.st_ino)
                var fs = st.files[path] ?? FileState()

                // 首次见到且 31 天未修改：旧内容不可能贡献近 30 天数据，记录元信息后跳过
                if (fs.offset == 0 || fs.device == nil), fs.days.isEmpty,
                   mtimeU > 0, Date(timeIntervalSince1970: mtimeU) < cutoff {
                    fs.offset = sizeU; fs.mtime = mtimeU; fs.device = statDev; fs.inode = statIno
                    st.files[path] = fs
                    continue
                }
                // 冷文件（超过 31 天无改动且无窗口内日桶）或非活跃历史文件（24h 内未修改）：仅凭 stat 跳过，零 open；
                // 近 24h 活跃文件仍执行下方 boundaryHash 校验，防止同大小同 mtime 原地覆写漏检。
                if fs.offset == sizeU, fs.mtime == mtimeU, fs.device == statDev, fs.inode == statIno {
                    let isCold = fs.days.isEmpty && fs.daysByModel.isEmpty
                        && mtimeU > 0 && Date(timeIntervalSince1970: mtimeU) < cutoff
                    let isInactive = mtimeU > 0 && abs(now.timeIntervalSince1970 - mtimeU) >= 86400
                    if isCold || (isInactive && (fs.offset == 0 || fs.boundary != nil)) {
                        continue
                    }
                }
                guard let fh = FileHandle(forReadingAtPath: path) else { rootFailed = true; continue }
                defer { try? fh.close() }
                var fileStat = stat()
                guard fstat(fh.fileDescriptor, &fileStat) == 0,
                      (fileStat.st_mode & S_IFMT) == S_IFREG else { rootFailed = true; continue }
                let fdSize = UInt64(max(0, fileStat.st_size))
                let fdMtime = mtimeFromStat(fileStat)
                let device = UInt64(bitPattern: Int64(fileStat.st_dev)), inode = UInt64(fileStat.st_ino)
                func boundaryHash(_ offset: UInt64) -> UInt64? {
                    let start = offset > 128 ? offset - 128 : 0
                    do {
                        try fh.seek(toOffset: start)
                        guard let data = try fh.read(upToCount: Int(offset - start)), data.count == Int(offset - start) else { return nil }
                        return data.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }
                    } catch { return nil }
                }
                let currentBoundary = fs.offset > 0 && fdSize >= fs.offset ? boundaryHash(fs.offset) : nil
                let changed = fdSize < fs.offset || (fs.device != nil && fs.device != device)
                    || (fs.inode != nil && fs.inode != inode)
                    || (fs.boundary != nil && fs.boundary != currentBoundary)
                    || (fs.offset == fdSize && fs.mtime != nil && fdMtime != 0 && fs.mtime != fdMtime)
                if changed || (fs.offset > 0 && (fs.device == nil || fs.inode == nil || fs.boundary == nil)) { fs = FileState() }
                if fs.offset == fdSize, fs.mtime == fdMtime, fs.device == device, fs.inode == inode {
                    continue
                }
                fs.device = device; fs.inode = inode
                do {
                    try fh.seek(toOffset: fs.offset)
                } catch {
                    rootFailed = true
                    continue
                }
                // 与 TokenScanner 同款分块读 + 行缓冲：首见的大文件不整份载入内存；
                // 只消费到最后一个完整换行，正在被写入的残缺行留给下次
                var pending = Data()
                var consumed = fs.offset
                var readError = false
                var eof = false
                while !eof {
                    autoreleasepool {
                        let chunk: Data
                        do {
                            // nil / empty = 已到文件末尾（offset 追平属正常状态）；抛错才置失败
                            guard let read = try fh.read(upToCount: 256 * 1024), !read.isEmpty else {
                                eof = true
                                return
                            }
                            chunk = read
                        } catch {
                            readError = true
                            eof = true
                            return
                        }
                        var start = chunk.startIndex
                        while let nl = chunk[start...].firstIndex(of: 10) {
                            pending.append(contentsOf: chunk[start..<nl])
                            parseLine(pending, cutoffKey: cutoffKey, maxKeepKey: maxKeepKey, formatter: formatter, into: &fs)
                            consumed += UInt64(pending.count) + 1
                            if pending.count > 512 * 1024 {
                                pending = Data()
                            } else {
                                pending.removeAll(keepingCapacity: true)
                            }
                            start = chunk.index(after: nl)
                        }
                        pending.append(contentsOf: chunk[start...])
                    }
                }
                if readError { rootFailed = true; continue }
                fs.boundary = boundaryHash(consumed)
                var postStat = fileStat
                let finalMtime = fstat(fh.fileDescriptor, &postStat) == 0 ? mtimeFromStat(postStat) : fdMtime
                if consumed > fs.offset {
                    fs.offset = consumed
                    fs.mtime = finalMtime
                    fs.days = fs.days.filter { $0.key >= cutoffKey && $0.key <= maxKeepKey }
                    fs.daysByModel = fs.daysByModel.filter { $0.key >= cutoffKey && $0.key <= maxKeepKey }
                    st.files[path] = fs
                } else if fs.mtime != finalMtime || st.files[path]?.device != device || st.files[path]?.inode != inode {
                    // EOF 无新字节：补记 mtime/device/inode 完成旧缓存条目迁移，
                    // 否则缺失元信息的条目每轮扫描都要空 open 一次
                    fs.mtime = finalMtime
                    st.files[path] = fs
                }
            }
            status[root] = rootFailed ? .failed : .available
            if rootFailed { enumedRoots.removeAll { $0 == resolvedRoot } }
        }

        for path in Array(st.files.keys) {
            if let root = seen[path] {
                // 普通文件直接由路径判断归属，只需为链接保存额外信息。
                let origin = path.hasPrefix(root + "/") ? nil : root
                if st.files[path]?.sourceRoot != origin { st.files[path]?.sourceRoot = origin }
            } else if st.files[path]?.sourceRoot.flatMap({ status[$0] }) == .available
                        || enumedRoots.contains(where: { path.hasPrefix($0 + "/") }) {
                st.files.removeValue(forKey: path)
            }
        }
        return status
    }

    /// 解析一批完整行，把 OpenAI 系模型的 usage 按日累加进 days。
    /// 时间字段：_createdAt(ms, Proma) / timestamp(ISO8601, Claude SDK) / time(ms, 兜底)；
    /// usage 位置：event.usage / 顶层 usage / message.usage（与 KimiUsage 同序）；
    /// input 含 cache read/write：对齐外部中转/用量 monitor 的总量口径
    ///（cache_read 是长会话每轮上下文全额重读，量级远大于净 input，别误当虚高）。
    static func parseLines(_ text: String, cutoffKey: String, into st: inout FileState) {
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            parseLine(Data(line.utf8), cutoffKey: cutoffKey, maxKeepKey: nil, into: &st)
        }
    }

    /// 解析单行字符串（兼容现有调用方，内部直走 Data 路径）
    static func parseLine(_ line: String, cutoffKey: String, into st: inout FileState) {
        parseLine(Data(line.utf8), cutoffKey: cutoffKey, maxKeepKey: nil, into: &st)
    }

    /// 解析单行字节：直接按 UTF-8 字节检索 `"usage"` 并喂给 JSONSerialization，免去 Data↔String 双重往返
    static func parseLine(_ data: Data, cutoffKey: String, maxKeepKey: String? = nil,
                          formatter: DateFormatter = dayFmt, into st: inout FileState) {
        guard data.range(of: usageNeedle) != nil,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return }
        // Proma result 行的 modelUsage / 顶层 usage 是全会话累计汇总，
        // 逐条 assistant 行已含每次调用，跳过汇总行避免双算
        if obj["modelUsage"] != nil || obj["type"] as? String == "result" { return }
        let t: Date
        if let ms = CodexNumber.finite(obj["_createdAt"]) {
            t = Date(timeIntervalSince1970: ms / 1000)
        } else if let ts = Fmt.iso(obj["timestamp"] as? String) {
            t = ts
        } else if let ms = CodexNumber.finite(obj["time"]) {
            t = Date(timeIntervalSince1970: ms / 1000)
        } else { return }
        let usage = (obj["event"] as? [String: Any])?["usage"] as? [String: Any]
            ?? obj["usage"] as? [String: Any]
            ?? (obj["message"] as? [String: Any])?["usage"] as? [String: Any]
        guard let usage = usage else { return }
        let model = (obj["message"] as? [String: Any])?["model"] as? String
            ?? obj["model"] as? String
        guard let model = model, isOpenAIModel(model) else { return }
        // input 键名有 snake_case 与 camelCase 两套，分别来自不同产方；同一 usage 只出
        // 一套——任一主键 finite 命中即整套生效，缺失才回退别名，防止两套同名含义双算
        let inputKeys = ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"]
        let inputAliases = ["input", "cacheRead", "cacheWrite"]
        let keys = inputKeys.contains(where: { CodexNumber.finite(usage[$0]) != nil }) ? inputKeys : inputAliases
        let counts = keys.compactMap { CodexNumber.nonnegativeInteger(usage[$0]) }
        let outputValue = CodexNumber.finite(usage["output_tokens"]) ?? CodexNumber.finite(usage["output"])
        let outputCount = CodexNumber.nonnegativeInteger(outputValue)
        guard !counts.isEmpty || outputCount != nil else { return }
        let input = counts.reduce(0.0) { $0 + Double($1) }
        let output = Double(outputCount ?? 0)
        let dayKey = formatter.string(from: t)
        if dayKey >= cutoffKey && (maxKeepKey == nil || dayKey <= maxKeepKey!) {
            var day = st.days[dayKey].flatMap { $0.count == 2 ? $0 : nil } ?? [0, 0]
            day[0] += input
            day[1] += output
            st.days[dayKey] = day
            var models = st.daysByModel[dayKey] ?? [:]
            var modelDay = models[model].flatMap { $0.count == 2 ? $0 : nil } ?? [0, 0]
            modelDay[0] += input
            modelDay[1] += output
            models[model] = modelDay
            st.daysByModel[dayKey] = models
        }
    }

    private static func sqliteImmutableURI(for path: String) -> String {
        let encoded = path
            .replacingOccurrences(of: "%", with: "%25")
            .replacingOccurrences(of: "?", with: "%3F")
            .replacingOccurrences(of: "#", with: "%23")
        return "file:\(encoded)?immutable=1"
    }

    /// hermes 用量库（sqlite，只读打开，绝不写入）。累计行与上次快照做差，
    /// delta 按 last_seen 归日；计数变小说明上游重置，rebase 不倒扣。
    /// 返回是否成功读取（库文件不存在由调用方先行排除，不算失败）。
    private static func scanHermes(path: String, cutoffKey: String, maxKeepKey: String,
                                   formatter df: DateFormatter, into st: inout State, failAfterRows: Int?) -> Bool {
        let sql = """
            SELECT session_id, model, billing_provider, billing_base_url, billing_mode, task,
                   input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, last_seen
            FROM session_model_usage
            """
        func openAndPrepare(target: String, flags: Int32) -> (OpaquePointer, OpaquePointer)? {
            var db: OpaquePointer?
            guard sqlite3_open_v2(target, &db, flags, nil) == SQLITE_OK, let db = db else {
                _ = db.map { sqlite3_close($0) }
                return nil
            }
            // 上游 hermes 写入中（WAL/锁）时等待而非整轮置败；只读打开绝不写入
            sqlite3_busy_timeout(db, 2000)
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt = stmt else {
                sqlite3_close(db)
                return nil
            }
            return (db, stmt)
        }
        // 只读目录里的 WAL 库缺 -shm 时常规 READONLY 会失败；回退 immutable URI 只读查询
        let prepared = openAndPrepare(target: path, flags: SQLITE_OPEN_READONLY)
            ?? openAndPrepare(target: sqliteImmutableURI(for: path), flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_URI)
        guard let (db, stmt) = prepared else { return false }
        defer { sqlite3_finalize(stmt); sqlite3_close(db) }

        var hs = st.hermes ?? HermesState()
        var alive = Set<String>()
        var rowsRead = 0
        var stepResult = sqlite3_step(stmt)
        while stepResult == SQLITE_ROW {
            defer {
                rowsRead += 1
                stepResult = rowsRead == failAfterRows ? SQLITE_IOERR : sqlite3_step(stmt)
            }
            func col(_ i: Int32) -> String {
                sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
            }
            let cols = (0...5).map { col(Int32($0)) }
            let model = cols[1]
            guard isOpenAIModel(model) else { continue }
            // 行身份键：无 '|' 时沿用原 6 段拼接保持状态兼容；任一列含 '|' 时改用长度前缀防碰撞
            let key: String = cols.contains(where: { $0.contains("|") })
                ? "v2:" + cols.map { "\($0.utf8.count):\($0)" }.joined(separator: "|")
                : cols.joined(separator: "|")
            alive.insert(key)
            // 无效行保留此前基准，不能先把异常值记进快照，等字段恢复时再多算或漏算。
            func count(_ index: Int32) -> Double? {
                switch sqlite3_column_type(stmt, index) {
                case SQLITE_NULL: return 0
                case SQLITE_INTEGER:
                    let value = sqlite3_column_int64(stmt, index)
                    return value >= 0 ? Double(value) : nil
                case SQLITE_FLOAT: return CodexNumber.nonnegativeInteger(sqlite3_column_double(stmt, index)).map(Double.init)
                case SQLITE_TEXT: return CodexNumber.nonnegativeInteger(col(index)).map(Double.init)
                default: return nil
                }
            }
            guard let input = count(6), let cumOut = count(7),
                  let read = count(8), let write = count(9) else { continue }
            let cumIn = input + read + write
            let rawLastSeen = sqlite3_column_double(stmt, 10)
            let lastSeen = rawLastSeen > 10_000_000_000 ? rawLastSeen / 1000.0 : rawLastSeen
            guard lastSeen.isFinite, lastSeen > 0, lastSeen < Date.distantFuture.timeIntervalSince1970 else { continue }
            let old = hs.rows[key].flatMap { $0.count == 2 ? $0 : nil } ?? [0, 0]
            guard cumIn != old[0] || cumOut != old[1] else { continue }
            let dayKey = df.string(from: Date(timeIntervalSince1970: lastSeen))
            guard dayKey <= maxKeepKey else { continue }
            let dIn = max(0, cumIn - max(0, old[0])), dOut = max(0, cumOut - max(0, old[1]))
            hs.rows[key] = [cumIn, cumOut]
            guard dIn > 0 || dOut > 0 else { continue }
            if dayKey >= cutoffKey {
                var day = hs.days[dayKey].flatMap { $0.count == 2 ? $0 : nil } ?? [0, 0]
                day[0] += dIn; day[1] += dOut
                hs.days[dayKey] = day
                var models = hs.daysByModel[dayKey] ?? [:]
                var modelDay = models[model].flatMap { $0.count == 2 ? $0 : nil } ?? [0, 0]
                modelDay[0] += dIn; modelDay[1] += dOut
                models[model] = modelDay
                hs.daysByModel[dayKey] = models
            }
        }
        guard stepResult == SQLITE_DONE else { return false }
        // 会话被 hermes 删除（ON DELETE CASCADE）的行：移出快照，停止差分
        hs.rows = hs.rows.filter { alive.contains($0.key) }
        hs.days = hs.days.filter { $0.key >= cutoffKey && $0.key <= maxKeepKey }
        hs.daysByModel = hs.daysByModel.filter { $0.key >= cutoffKey && $0.key <= maxKeepKey }
        st.hermes = hs
        return true
    }

    /// 按日聚合 → 今日/近7天/近30天（含今天共 7/30 个日历日，与 TokenScanner 一致）
    private static func buckets(_ st: State, now: Date, formatter df: DateFormatter,
                                nowledge: NowledgeUsageReader.State? = nil, cindy: CindyUsageReader.State? = nil) -> Result {
        let todayKey = df.string(from: now)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = df.timeZone
        let d7Key = df.string(from: calendar.date(byAdding: .day, value: -6, to: now) ?? now.addingTimeInterval(-6 * 86400))
        let d30Key = df.string(from: calendar.date(byAdding: .day, value: -29, to: now) ?? now.addingTimeInterval(-29 * 86400))
        var allDays: [String: [Double]] = [:]
        var allModels: [String: [String: [Double]]] = [:]
        func add(_ values: [Double], to total: inout [Double]) {
            total[0] += values[0]
            total[1] += values[1]
        }
        func mergeModels(_ models: [String: [Double]], on day: String) {
            for (model, values) in models where values.count >= 2 {
                add(values, to: &allModels[day, default: [:]][model, default: [0, 0]])
            }
        }
        func mergeDays(_ days: [String: [Double]], models: [String: [String: [Double]]]) {
            for (day, v) in days where v.count >= 2 {
                add(v, to: &allDays[day, default: [0, 0]])
            }
            for (day, values) in models { mergeModels(values, on: day) }
        }
        for file in st.files.values { mergeDays(file.days, models: file.daysByModel) }
        if let hermes = st.hermes {
            mergeDays(hermes.days, models: hermes.daysByModel)
        }
        func mergeLedger(_ models: [String: [Double]], on day: String) {
            mergeModels(models, on: day)
            for model in models.values where model.count == 2 {
                add(model, to: &allDays[day, default: [0, 0]])
            }
        }
        if let nowledge {
            for (day, values) in nowledge.days { mergeLedger(values.models, on: day) }
        }
        if let cindy {
            for (day, models) in cindy.days { mergeLedger(models, on: day) }
        }
        var r = Result()
        for (day, v) in allDays where v.count >= 2 && day >= d30Key && day <= todayKey {
            r.dailyTotals[day] = v[0] + v[1]
            r.thirty.input += v[0]; r.thirty.output += v[1]
            if day >= d7Key { r.seven.input += v[0]; r.seven.output += v[1] }
            if day >= todayKey { r.today.input += v[0]; r.today.output += v[1] }
        }
        for (day, models) in allModels where day >= d30Key && day <= todayKey {
            for (model, values) in models {
                addModel(&r.thirty.models, name: model, values: values)
                if day >= d7Key { addModel(&r.seven.models, name: model, values: values) }
                if day >= todayKey { addModel(&r.today.models, name: model, values: values) }
            }
        }
        if let nowledge {
            let starts = [todayKey, d7Key, d30Key]
            r.nowledgeUnreportedCalls = starts.map { start in
                nowledge.days.reduce(0) { total, pair in
                    guard pair.key >= start, pair.key <= todayKey else { return total }
                    let (sum, overflow) = total.addingReportingOverflow(pair.value.unreportedCalls)
                    return overflow ? Int64.max : sum
                }
            }
        }
        return r
    }

    private static func addModel(_ models: inout [String: ModelTokenUsage], name: String, values: [Double]) {
        guard values.count == 2, values[0] + values[1] > 0 else { return }
        var stats = models[name] ?? ModelTokenUsage()
        stats.input += values[0]; stats.output += values[1]; stats.total += values[0] + values[1]
        models[name] = stats
    }

    private static func loadStateDecoded(at path: String, stateCache: inout [String: CachedState]) -> State? {
        guard let fp = fingerprint(at: path) else {
            stateCache.removeValue(forKey: path)
            return nil
        }
        if let cached = stateCache[path], cached.fingerprint == fp {
            return cached.state
        }
        guard let data = FileManager.default.contents(atPath: path),
              let s = try? JSONDecoder().decode(State.self, from: data) else {
            stateCache.removeValue(forKey: path)
            return nil
        }
        stateCache[path] = CachedState(fingerprint: fp, state: s)
        return s
    }

    @discardableResult private static func saveState(_ s: State, at path: String, stateCache: inout [String: CachedState]) -> Bool {
        guard let data = try? JSONEncoder().encode(s) else { return false }
        // 复用凭据链的原子写：UUID 临时名 + rename + 仅所有者权限（与 TokenScanner 同口径）
        do {
            try AtomicJSONFile.replace(data, at: path)
            if let fp = fingerprint(at: path) {
                stateCache[path] = CachedState(fingerprint: fp, state: s)
            }
            return true
        } catch {
            NSLog("[CodexUsage] ExternalTokenScanner saveState failed at %@: %@", path, error.localizedDescription)
            return false
        }
    }
}

import Foundation
import Darwin

// MARK: - 本地会话 token 统计（增量扫描 ~/.codex/sessions）
//
// 扫描 rollout-*.jsonl 和 .jsonl.zst；累计 token 按事件本地日期做差分。
// 缺少时间的旧事件回退到文件名日期；明文追加按 offset 分块读取，压缩档变化时重解。
// 未变化文件复用缓存，明文和同名归档并存时只计一次；冷文件在文件名及修改日都过窗时跳过。

struct ModelTokenUsage {
    var input = 0.0
    var output = 0.0
    var total = 0.0
}

/// 模型响应 / 缓存命中卡的逐请求统计（token_usage_record 管线，与累计差分管线完全独立）。
/// 字段与 FileEntry.recordDaysByModel 的扁平 15 值布局一一对应：
/// requests, sumDur, sumOut, sumIn, sumCached, sumCacheWrite, hist[8], timedOut。
/// 口径（docs/plans/2026-11-15-model-response-cache-cards.md「口径定义」）：
/// usage 是逐请求终值，绝不求和 turn_token_usage/thread_token_usage 等累计值。
struct ModelRunStats: Equatable {
    var requests = 0.0
    var sumDuration = 0.0
    var sumOutput = 0.0
    var timedOutput = 0.0
    var sumInput = 0.0
    var sumCached = 0.0
    var sumCacheWrite = 0.0
    var histogram = [Double](repeating: 0, count: 8)

    /// 耗时直方图桶上界（秒）；dur ≤ 0 与 > 900 的记录在入桶前已被守卫剔除
    static let bucketUpperSeconds: [Double] = [1, 2, 4, 8, 16, 32, 64, 900]

    /// 加权 tok/s = SUM(output_tokens) / SUM(dur)（分母秒），按模型分组汇总口径；
    /// 无耗时证据（如整文件回退记录）→ nil（UI 显 —）
    var weightedTps: Double? {
        sumDuration > 0 ? timedOutput / sumDuration : nil
    }

    /// 中位耗时：8 桶直方图累积插值——累积计数跨过 n/2 的桶内按计数占比线性插值
    var medianSeconds: Double? {
        let timedRequests = histogram.reduce(0, +)
        guard timedRequests > 0 else { return nil }
        let target = timedRequests / 2
        var cumulative = 0.0
        var lower = 0.0
        for (index, count) in histogram.enumerated() {
            if cumulative + count >= target {
                guard count > 0 else { return lower }
                return lower + (target - cumulative) / count * (Self.bucketUpperSeconds[index] - lower)
            }
            cumulative += count
            lower = Self.bucketUpperSeconds[index]
        }
        return nil   // 直方图无质量：无耗时证据（回退记录）
    }

    /// 缓存证据：窗口内存在 cached > 0 或 cache_write > 0 的记录；
    /// 无证据 → 命中率 nil（区分「没有缓存数据」与「0% 命中」）
    var hasCacheEvidence: Bool { sumCached > 0 || sumCacheWrite > 0 }

    /// 命中率 = SUM(cached_input_tokens) / SUM(input_tokens)（input 为含缓存总输入）
    var cacheHitRate: Double? {
        hasCacheEvidence && sumInput > 0 ? sumCached / sumInput : nil
    }

    /// 周期汇总（跨模型合计）：响应卡/缓存卡的 bucket 行与 --once 摘要共用
    static func combine(_ runs: [String: ModelRunStats]) -> ModelRunStats {
        var result = ModelRunStats()
        for stats in runs.values {
            result.requests += stats.requests
            result.sumDuration += stats.sumDuration
            result.sumOutput += stats.sumOutput
            result.timedOutput += stats.timedOutput
            result.sumInput += stats.sumInput
            result.sumCached += stats.sumCached
            result.sumCacheWrite += stats.sumCacheWrite
            for i in 0..<8 { result.histogram[i] += stats.histogram[i] }
        }
        return result
    }
}

enum TokenScanner {
    struct FileEntry: Codable {
        var device: UInt64?
        var inode: UInt64?
        var boundary: Data?
        var size: Int64 = 0
        var mtime: Double = 0
        var offset: UInt64 = 0
        var previous: [Double] = [0, 0, 0]
        var currentModel: String?
        var days: [String: [Double]] = [:]
        var daysByModel: [String: [String: [Double]]] = [:]
        // v4：token_usage_record 双统计管线（与上方累计差分完全独立，绝不混算）。
        // turnStartTs/boundaryTs/usageSource 持久化保证 append 增量恢复正确；
        // recordDaysByModel: day → model → 15 值（requests, sumDur, sumOut, sumIn,
        // sumCached, sumCacheWrite, hist[8], timedOut），随 days 一起按 cutoff30 修剪。
        var turnStartTs: Double?
        var boundaryTs: Double?
        // 0=未定；1=record 源；2=整文件零 record 时回退 token_count.info.last_token_usage（先到先得）
        var usageSource: Int = 0
        var recordDaysByModel: [String: [String: [Double]]] = [:]
        // v5 兼容扩展，旧缓存只重读今天活跃过的文件。
        var accountUsage: AccountUsageScanner?
        // v4→v5 迁移标记：可读文件强制全量重建 timedOutput，暂不可读时保留旧总量直至恢复可读
        var needsRebuild: Bool? = nil
    }
    // Model dimensions require one rebuild; aggregate totals keep the original accounting rules.
    // v4：新增 recordDaysByModel 字段；v5 扩展为 15 值布局（补齐 timedOut）并支持增量迁移重建。
    struct State: Codable {
        var version: Int = 5
        var files: [String: FileEntry] = [:]
        var sampleDate: String?
        var fileTimeZone: String?
    }
    struct Result {
        var today = Stats()
        var seven = Stats()
        var thirty = Stats()
        var error: String?
        var sourceStatus: UsageSourceStatus = .available
        var isPartial = false
        var sampleDate: String?
        var dailyTotals: [String: Double] = [:]
    }
    struct Stats {
        var input = 0.0
        var output = 0.0
        var total = 0.0
        var files = 0
        var models: [String: ModelTokenUsage] = [:]
        var runs: [String: ModelRunStats] = [:]   // 模型响应/缓存命中卡（token_usage_record 管线）
        var accountTotals: [AccountUsageWindow: Double] = [:]   // 仅今日，按套餐和周重置时间匹配
    }

    static let sessionsRoot = NSHomeDirectory() + "/.codex/sessions"
    static let defaultStatePath = NSHomeDirectory()
        + "/Library/Application Support/CodexUsage/scan-state-v5.json"
    private static let lock = NSLock()
    private static var cache: State?
    // 逐行预筛常量（提升为静态只读，避免每个文件扫描重复构造 Data）
    private static let needle = Data("\"total_token_usage\"".utf8)
    private static let contextNeedle = Data("\"turn_context\"".utf8)
    private static let recordNeedle = Data("\"token_usage_record\"".utf8)
    private static let countNeedle = Data("\"token_count\"".utf8)
    // call_output 不带引号：custom_tool_call_output / function_call_output 的
    // 值内部不含 "call_output" 字面（前置是 `_`），裸子串才能同时覆盖两种
    private static let callOutputNeedle = Data("call_output".utf8)
    private static let taskStartNeedle = Data("\"task_started\"".utf8)

    private static func realPath(_ p: String, cache: inout [String: String]) -> String {
        if let hit = cache[p] { return hit }
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        let resolved = realpath(p, &buf) != nil ? String(cString: buf) : p
        cache[p] = resolved
        return resolved
    }

    private static func mtimeFromStat(_ st: stat) -> Double {
        Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
    }

    static func scan(root: String = sessionsRoot,
                     statePath: String = defaultStatePath,
                     now: Date = Date(),
                     legacyStatePath: String? = nil,
                     timeZone: TimeZone = .current) -> Result {
        lock.lock(); defer { lock.unlock() }
        let loaded = loadState(at: statePath, legacyStatePath: legacyStatePath)
        var st = loaded.state
        var dirty = loaded.migrated
        if st.fileTimeZone != timeZone.identifier {
            // 日桶已丢失具体时刻，不能平移日期或从旧 offset 续扫。
            // 无时区的旧版缓存沿用 v4 迁移策略：可读时重建，暂不可读时保留旧值。
            if st.fileTimeZone == nil {
                for path in st.files.keys { st.files[path]?.needsRebuild = true }
            } else {
                st.files.removeAll()
            }
            st.fileTimeZone = timeZone.identifier
            dirty = true
        }
        var pathCache: [String: String] = [:]
        // 窗口口径：含今天共 7 / 30 个日历日（起算日 = 今天 −6 / −29 天）
        let df = LocalScanDay.formatter(in: timeZone)
        let todayKey = df.string(from: now)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let dayStart = calendar.startOfDay(for: now)
        let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart.addingTimeInterval(86400)
        let cutoff7 = df.string(from: calendar.date(byAdding: .day, value: -6, to: now) ?? now.addingTimeInterval(-6 * 86400))
        let cutoff30 = df.string(from: calendar.date(byAdding: .day, value: -29, to: now) ?? now.addingTimeInterval(-29 * 86400))
        var seen = Set<String>()
        var enumed = false
        var enumFailed = false
        var readFailed = false
        for path in Array(st.files.keys) {
            guard var entry = st.files[path] else { continue }
            let before = entry.days.count + entry.daysByModel.count + entry.recordDaysByModel.count
            entry.days = entry.days.filter { $0.key >= cutoff30 }
            entry.daysByModel = entry.daysByModel.filter { $0.key >= cutoff30 }
            entry.recordDaysByModel = entry.recordDaysByModel.filter { $0.key >= cutoff30 }
            let expired = entry.accountUsage.map { $0.day != todayKey } ?? false
            if expired { entry.accountUsage = nil }
            // 迁移当天旧缓存，包括最后一次请求跨扫描才拿到 token_count 的场景。
            let recentRecord = entry.usageSource == 1 && (entry.boundaryTs ?? 0) >= dayStart.timeIntervalSince1970
            let rebuild = entry.accountUsage == nil && entry.needsRebuild != true &&
                (entry.days[todayKey] != nil || entry.recordDaysByModel[todayKey] != nil || recentRecord)
            if rebuild { entry.needsRebuild = true }
            if expired || rebuild || before != entry.days.count + entry.daysByModel.count + entry.recordDaysByModel.count {
                dirty = true
                st.files[path] = entry
            }
        }
        var isDirectory: ObjCBool = false
        let rootExists = FileManager.default.fileExists(atPath: root, isDirectory: &isDirectory)
        if !rootExists || !isDirectory.boolValue { enumFailed = true }
        let resolvedRoot = rootExists && isDirectory.boolValue ? realPath(root, cache: &pathCache) : root
        if rootExists && isDirectory.boolValue, let enumm = FileManager.default.enumerator(
            at: URL(fileURLWithPath: resolvedRoot),
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles],
            errorHandler: { _, _ in enumFailed = true; return true }) {
            enumed = true
            for case let url as URL in enumm {
                let name = url.lastPathComponent
                guard name.hasPrefix("rollout-"),
                      name.hasSuffix(".jsonl") || name.hasSuffix(".jsonl.zst"),
                      let fallbackDay = dayFromFilename(name, formatter: df) else { continue }
                let compressed = name.hasSuffix(".zst")
                // During compression both representations may coexist; count the live file once.
                if compressed && FileManager.default.fileExists(atPath: String(url.path.dropLast(4))) { continue }
                let path = realPath(url.path, cache: &pathCache)
                guard seen.insert(path).inserted else { continue }
                var pathStat = stat()
                guard stat(path, &pathStat) == 0 else { readFailed = true; continue }
                // 仅处理普通文件，避免 FIFO/socket 等特殊文件阻塞 open
                guard (pathStat.st_mode & S_IFMT) == S_IFREG else { continue }
                let statSize = Int64(max(0, pathStat.st_size))
                let statMtime = mtimeFromStat(pathStat)
                let statDevice = UInt64(pathStat.st_dev)
                let statInode = UInt64(pathStat.st_ino)

                let cached = st.files[path]
                let valid = cached.map { entry in
                    entry.previous.count == 3 && entry.days.values.allSatisfy { $0.count == 3 }
                        && entry.daysByModel.values.allSatisfy { models in
                            models.values.allSatisfy { $0.count == 3 }
                        }
                        && entry.recordDaysByModel.values.allSatisfy { models in
                            models.values.allSatisfy { $0.count == 15 }
                        }
                        && (compressed || entry.offset <= UInt64(max(0, entry.size)))
                } ?? true
                if !valid { st.files.removeValue(forKey: path); dirty = true }
                let old = valid ? cached : nil
                // An old filename may still be active: only skip when its mtime is also outside the window.
                if old == nil && fallbackDay < cutoff30 && statMtime > 0 &&
                    df.string(from: Date(timeIntervalSince1970: statMtime)) < cutoff30 { continue }
                if let e = old, e.needsRebuild != true {
                    let isCold = e.days.isEmpty && e.recordDaysByModel.isEmpty
                        && statMtime > 0 && df.string(from: Date(timeIntervalSince1970: statMtime)) < cutoff30
                    if isCold && e.size == statSize && e.mtime == statMtime
                        && e.device == statDevice && e.inode == statInode {
                        continue
                    }
                    // 非活跃历史文件（24h 内未修改）仅凭 stat 跳过，避免每 5 分钟对数百个历史文件做 open+fstat+pread+close；
                    // 近 24h 活跃文件仍执行下方 boundary pread，确保同大小同 mtime 原地覆写也能被捕获。
                    let isInactive = statMtime > 0 && abs(now.timeIntervalSince1970 - statMtime) >= 86400
                    if isInactive && e.size == statSize && e.mtime == statMtime
                        && e.device == statDevice && e.inode == statInode
                        && (e.boundary != nil || (!compressed && e.offset == 0)) {
                        continue
                    }
                }
                // 单次 open 贯穿 fstat、边界校验、增量读取、收尾 fstat 与新边界 pread，消除三次 open TOCTOU
                guard let handle = FileHandle(forReadingAtPath: path) else { readFailed = true; continue }
                defer { try? handle.close() }
                var fileStat = stat()
                guard fstat(handle.fileDescriptor, &fileStat) == 0,
                      (fileStat.st_mode & S_IFMT) == S_IFREG else { readFailed = true; continue }
                let fdSize = Int64(max(0, fileStat.st_size))
                let fdMtime = mtimeFromStat(fileStat)
                let device = UInt64(fileStat.st_dev), inode = UInt64(fileStat.st_ino)
                var boundaryMatches = false
                if let e = old, e.needsRebuild != true, e.device == device, e.inode == inode, let boundary = e.boundary {
                    let boundaryEnd = compressed ? UInt64(max(0, e.size)) : e.offset
                    if boundaryEnd <= UInt64(max(0, fdSize)) && boundaryEnd >= UInt64(boundary.count) {
                        var bytes = [UInt8](repeating: 0, count: boundary.count)
                        let n = bytes.withUnsafeMutableBytes { pread(handle.fileDescriptor, $0.baseAddress, boundary.count, off_t(boundaryEnd - UInt64(boundary.count))) }
                        boundaryMatches = n == boundary.count && Data(bytes) == boundary
                    }
                }
                if let e = old, e.needsRebuild != true, e.size == fdSize, e.mtime == fdMtime, boundaryMatches { continue }
                var entry = old ?? FileEntry()
                let append = !compressed && old != nil && old?.needsRebuild != true && boundaryMatches && fdSize > entry.size
                if !append { entry = FileEntry() }
                entry.needsRebuild = nil
                var pending = Data()
                var consumed: UInt64 = 0
                var accountUsage = entry.accountUsage ?? AccountUsageScanner(day: todayKey)
                // v4 record 管线的逐文件暂存：与 token_count 差分完全独立
                var sawRecord = false
                var fallback: (input: Double, cached: Double, write: Double,
                               output: Double, day: String, model: String)?
                func parseLine(_ line: Data) {
                    let isUsageLine = line.range(of: needle) != nil || line.range(of: contextNeedle) != nil
                        || line.range(of: recordNeedle) != nil || line.range(of: callOutputNeedle) != nil
                        || line.range(of: taskStartNeedle) != nil
                    guard isUsageLine || (accountUsage.awaitingCount && line.range(of: countNeedle) != nil) else { return }
                    guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                          let payload = obj["payload"] as? [String: Any] else { accountUsage.cancelPending(); return }
                    let type = obj["type"] as? String
                    let payloadType = payload["type"] as? String
                    if accountUsage.awaitingCount && type == "event_msg" && payloadType == "token_count" {
                        let date = Fmt.parseDateValue(obj["timestamp"])
                        accountUsage.count(payload, at: date.flatMap { $0 >= dayStart && $0 < dayEnd ? $0 : nil })
                    }
                    guard isUsageLine else { return }   // 额外探测缺 total 的快照不能改变原有统计
                    if type == "turn_context" {
                        if let model = (payload["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !model.isEmpty {
                            entry.currentModel = model
                        }
                        return
                    }
                    // 请求起点：turn 内首请求取 task_started；跨 turn 边界不串（task_started 重置两者）
                    if type == "event_msg", payloadType == "task_started" {
                        accountUsage.cancelPending()
                        if let ts = Fmt.parseDateValue(obj["timestamp"])?.timeIntervalSince1970 {
                            entry.turnStartTs = ts
                            entry.boundaryTs = ts
                        }
                        return
                    }
                    // 后续请求起点取最近一次 tool_call_output；早于 turn 起点的注入输出
                    //（environment_context 类）不推边界；乱序输出取较大者防止边界倒退
                    if type == "response_item",
                       payloadType == "custom_tool_call_output" || payloadType == "function_call_output" {
                        if let ts = Fmt.parseDateValue(obj["timestamp"])?.timeIntervalSince1970,
                           let start = entry.turnStartTs, ts >= start {
                            entry.boundaryTs = max(entry.boundaryTs ?? ts, ts)
                        }
                        return
                    }
                    if type == "token_usage_record" {
                        accountUsage.cancelPending()
                        // usageSource==2：整文件已由 last_token_usage 回退取得所有权（先到先得），
                        // 不混入 record 防双计；record 源文件（0/1）正常写入
                        guard let usage = payload["usage"] as? [String: Any],
                              let date = Fmt.parseDateValue(obj["timestamp"]) else { return }
                        if date >= dayStart && date < dayEnd { accountUsage.record(payload, at: date) }
                        sawRecord = true
                        if entry.usageSource == 2 { entry.recordDaysByModel = [:] }
                        entry.usageSource = 1
                        let ts = date.timeIntervalSince1970
                        // 端到端耗时 = record 时刻 − max(最近边界, turn 起点)；无任何边界 → dur 0 被守卫剔除
                        var startCandidate = entry.boundaryTs
                        if let turnStart = entry.turnStartTs {
                            startCandidate = max(startCandidate ?? turnStart, turnStart)
                        }
                        let dur = ts - (startCandidate ?? ts)
                        let input = CodexNumber.finite(usage["input_tokens"]) ?? 0
                        let output = CodexNumber.finite(usage["output_tokens"]) ?? 0
                        let cached = CodexNumber.finite(usage["cached_input_tokens"]) ?? 0
                        let write = CodexNumber.finite(usage["cache_write_input_tokens"]) ?? 0
                        // 无效记录整条剔除（timing 与缓存都不进）：dur ≤ 0、dur > 900s（挂起/休眠污染）、input ≤ 0
                        if dur > 0, dur <= 900, input > 0 {
                            let dayKey = df.string(from: date)   // 事件本地日；时间戳已解析成功
                            let model = entry.currentModel ?? "未知模型"
                            var models = entry.recordDaysByModel[dayKey] ?? [:]
                            var bucket = models[model] ?? [Double](repeating: 0, count: 15)
                            bucket[0] += 1
                            bucket[1] += dur
                            bucket[2] += output
                            bucket[14] += output
                            bucket[3] += input
                            bucket[4] += cached
                            bucket[5] += write
                            if let index = ModelRunStats.bucketUpperSeconds.firstIndex(where: { dur <= $0 }) {
                                bucket[6 + index] += 1
                            }
                            models[model] = bucket
                            entry.recordDaysByModel[dayKey] = models
                        }
                        // 处理完置回退起点：连续无工具 record 的下一请求从上一 record 时刻起算
                        entry.boundaryTs = ts
                        return
                    }
                    guard type == "event_msg",
                          payloadType == "token_count",
                          let info = payload["info"] as? [String: Any] else { return }
                    var resolvedDay: String?
                    func eventDay() -> String {
                        if let d = resolvedDay { return d }
                        let d = Fmt.parseDateValue(obj["timestamp"]).map { df.string(from: $0) } ?? fallbackDay
                        resolvedDay = d
                        return d
                    }
                    // v4 回退候选：info.last_token_usage（逐请求口径，含 cached 字段）。
                    // 纯增量采集，不改下方差分语义；仅整文件零 record 时在文件级提交一次
                    if let last = info["last_token_usage"] as? [String: Any],
                       let lastInput = CodexNumber.finite(last["input_tokens"]), lastInput > 0 {
                        fallback = (lastInput,
                                    CodexNumber.finite(last["cached_input_tokens"]) ?? 0,
                                    CodexNumber.finite(last["cache_write_input_tokens"]) ?? 0,
                                    CodexNumber.finite(last["output_tokens"]) ?? 0,
                                    eventDay(),
                                    entry.currentModel ?? "未知模型")
                    }
                    guard let usage = info["total_token_usage"] as? [String: Any],
                          let input = CodexNumber.finite(usage["input_tokens"]), input >= 0,
                          let output = CodexNumber.finite(usage["output_tokens"]), output >= 0,
                          let total = CodexNumber.finite(usage["total_tokens"]), total >= 0 else { return }
                    let values = [input, output, total]
                    let day = eventDay()
                    let deltas = values.indices.map { max(0, values[$0] - entry.previous[$0]) }
                    var bucket = entry.days[day] ?? [0, 0, 0]
                    for i in 0..<3 { bucket[i] += deltas[i] }
                    entry.days[day] = bucket
                    let model = entry.currentModel ?? "未知模型"
                    var models = entry.daysByModel[day] ?? [:]
                    var modelBucket = models[model] ?? [0, 0, 0]
                    for i in 0..<3 { modelBucket[i] += deltas[i] }
                    models[model] = modelBucket
                    entry.daysByModel[day] = models
                    entry.previous = values
                }
                func consume(_ chunk: Data) {
                    var start = chunk.startIndex
                    while let newline = chunk[start...].firstIndex(of: 10) {
                        pending.append(contentsOf: chunk[start..<newline])
                        parseLine(pending)
                        consumed += UInt64(pending.count + 1)
                        if pending.count > 512 * 1024 {
                            pending = Data()
                        } else {
                            pending.removeAll(keepingCapacity: true)
                        }
                        start = chunk.index(after: newline)
                    }
                    pending.append(contentsOf: chunk[start...])
                }
                var readOK = true
                if compressed {
                    do {
                        try handle.seek(toOffset: 0)
                        readOK = streamZstd(handle: handle) { chunk in consume(chunk) }
                        if readOK && !pending.isEmpty { parseLine(pending); consumed += UInt64(pending.count) }
                    } catch { readOK = false }
                } else {
                    do {
                        try handle.seek(toOffset: entry.offset)
                        var eof = false
                        while !eof {
                            try autoreleasepool {
                                guard let chunk = try handle.read(upToCount: 256 * 1024), !chunk.isEmpty else { eof = true; return }
                                consume(chunk)
                            }
                        }
                    } catch { readOK = false }
                }
                guard readOK else { readFailed = true; continue }
                // Pending bytes are intentionally reread when the writer finishes that line.
                entry.offset += consumed
                var postStat = fileStat
                if fstat(handle.fileDescriptor, &postStat) == 0 {
                    entry.size = max(Int64(max(0, postStat.st_size)), compressed ? fdSize : Int64(entry.offset))
                    entry.mtime = mtimeFromStat(postStat)
                } else {
                    entry.size = max(fdSize, compressed ? fdSize : Int64(entry.offset))
                    entry.mtime = fdMtime
                }
                entry.device = device; entry.inode = inode
                let boundaryEnd = compressed ? UInt64(max(0, entry.size)) : entry.offset
                let count = Int(min(boundaryEnd, 64))
                if count > 0 {
                    var bytes = [UInt8](repeating: 0, count: count)
                    let n = bytes.withUnsafeMutableBytes { pread(handle.fileDescriptor, $0.baseAddress, count, off_t(boundaryEnd - UInt64(count))) }
                    guard n == count else { readFailed = true; continue }
                    entry.boundary = Data(bytes)
                } else {
                    entry.boundary = Data()
                }
                // v4 统计源声明（先到先得）：文件内出现过 record → record 源；
                // 整文件零 record 且存在 last_token_usage 候选才整文件级回退一份
                //（旧格式只有累计 total 的贡献为 0；回退记录无耗时证据 → tok/s 与中位 —）
                if entry.usageSource != 1 {
                    if sawRecord {
                        entry.usageSource = 1
                    } else if let fb = fallback {
                        entry.recordDaysByModel = [:]
                        var models = entry.recordDaysByModel[fb.day] ?? [:]
                        var bucket = models[fb.model] ?? [Double](repeating: 0, count: 15)
                        bucket[0] += 1
                        bucket[2] += fb.output
                        bucket[3] += fb.input
                        bucket[4] += fb.cached
                        bucket[5] += fb.write
                        // sumDur 与 histogram 保持 0：无耗时证据
                        models[fb.model] = bucket
                        entry.recordDaysByModel[fb.day] = models
                        entry.usageSource = 2
                    }
                }
                entry.days = entry.days.filter { $0.key >= cutoff30 }
                entry.daysByModel = entry.daysByModel.filter { $0.key >= cutoff30 }
                entry.recordDaysByModel = entry.recordDaysByModel.filter { $0.key >= cutoff30 }
                if accountUsage.hasEvidence || entry.days[todayKey] != nil || entry.recordDaysByModel[todayKey] != nil ||
                    (entry.usageSource == 1 && (entry.boundaryTs ?? 0) >= dayStart.timeIntervalSince1970) {
                    entry.accountUsage = accountUsage
                }
                st.files[path] = entry
                dirty = true
            }
        }
        // 枚举部分失败（子目录暂不可读）时不清理未见面：保留旧条目避免误删仍在窗口内的贡献，
        // 目录恢复可读后下一轮自然收敛（ExternalTokenScanner 同口径）
        if enumed && !enumFailed {
            for path in Array(st.files.keys) where !seen.contains(path) { st.files.removeValue(forKey: path); dirty = true }
        }
        if enumed && !enumFailed && !readFailed && st.sampleDate != todayKey { st.sampleDate = todayKey; dirty = true }
        if dirty { _ = saveState(st, to: statePath) }
        var r = Result()
        r.sourceStatus = (!enumed || enumFailed || readFailed) ? (!rootExists && st.sampleDate == nil && st.files.isEmpty ? .absent : .failed) : .available
        r.isPartial = (enumFailed || readFailed) && (st.sampleDate != nil || !st.files.isEmpty)
        r.sampleDate = st.sampleDate
        if !enumed || enumFailed || readFailed { r.error = "无法完整读取 \(root)" }
        if r.sourceStatus == .available {
            r.today.accountTotals = AccountUsageScanner.totals(st.files.values.compactMap(\.accountUsage), day: todayKey, now: now)
        }
        for e in st.files.values {
            var today = [0.0, 0.0, 0.0], seven = today, thirty = today
            for (day, values) in e.days where day <= todayKey && values.count == 3 {
                if day >= cutoff30 { r.dailyTotals[day, default: 0] += values[2] }
                for i in 0..<3 {
                    if day == todayKey { today[i] += values[i] }
                    if day >= cutoff7 { seven[i] += values[i] }
                    if day >= cutoff30 { thirty[i] += values[i] }
                }
            }
            add(&r.today, today); add(&r.seven, seven); add(&r.thirty, thirty)
            for (day, models) in e.daysByModel where day <= todayKey {
                for (model, values) in models {
                    if day == todayKey { addModel(&r.today.models, name: model, values: values) }
                    if day >= cutoff7 { addModel(&r.seven.models, name: model, values: values) }
                    if day >= cutoff30 { addModel(&r.thirty.models, name: model, values: values) }
                }
            }
            // v4 双统计：镜像 daysByModel 的窗口口径聚合 record 管线，绝不与累计差分混算
            for (day, models) in e.recordDaysByModel where day <= todayKey {
                for (model, values) in models {
                    if day == todayKey { addRun(&r.today.runs, name: model, values: values) }
                    if day >= cutoff7 { addRun(&r.seven.runs, name: model, values: values) }
                    if day >= cutoff30 { addRun(&r.thirty.runs, name: model, values: values) }
                }
            }
        }
        return r
    }

    private static func dayFromFilename(_ name: String, formatter: DateFormatter) -> String? {
        guard name.count >= 18 else { return nil }
        let day = String(name.dropFirst("rollout-".count).prefix(10))
        return formatter.date(from: day) == nil ? nil : day
    }

    private static func add(_ s: inout Stats, _ values: [Double]) {
        guard values.count == 3, values[2] > 0 else { return }
        s.input += values[0]; s.output += values[1]; s.total += values[2]; s.files += 1
    }

    private static func addModel(_ models: inout [String: ModelTokenUsage], name: String, values: [Double]) {
        guard values.count == 3, values[2] > 0 else { return }
        var stats = models[name] ?? ModelTokenUsage()
        stats.input += values[0]; stats.output += values[1]; stats.total += values[2]
        models[name] = stats
    }

    /// record 管线窗口聚合：15 值布局 → ModelRunStats（requests>0 才计入）
    private static func addRun(_ runs: inout [String: ModelRunStats], name: String, values: [Double]) {
        guard values.count == 15, values[0] > 0 else { return }
        var stats = runs[name] ?? ModelRunStats()
        stats.requests += values[0]
        stats.sumDuration += values[1]
        stats.sumOutput += values[2]
        stats.timedOutput += values[14]
        stats.sumInput += values[3]
        stats.sumCached += values[4]
        stats.sumCacheWrite += values[5]
        for i in 0..<8 { stats.histogram[i] += values[6 + i] }
        runs[name] = stats
    }

    /// Decode incrementally; callers stage all changes until the complete frame is verified.
    static func streamZstd(path: String, consume: (Data) -> Void) -> Bool {
        guard let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }
        return streamZstd(handle: handle, consume: consume)
    }

    private static func streamZstd(handle: FileHandle, consume: (Data) -> Void) -> Bool {
        guard let stream = cu_zstd_stream_create() else { return false }
        defer { cu_zstd_stream_free(stream) }
        let chunkSize = 256 * 1024
        var output = [UInt8](repeating: 0, count: chunkSize)
        var total = 0
        var remaining = 1
        var sawInput = false
        do {
            var eof = false
            while !eof {
                let ok: Bool = try autoreleasepool {
                    guard let input = try handle.read(upToCount: chunkSize), !input.isEmpty else {
                        eof = true
                        return true
                    }
                    sawInput = true
                    var position = 0
                    var drainedFull = false
                    while position < input.count || (drainedFull && remaining > 0) {
                        let drainingEOF = position == input.count
                        var shouldBreak = false
                        let stepOK: Bool = autoreleasepool {
                            var written = 0
                            let previous = position
                            let rc = input.withUnsafeBytes { src in
                                output.withUnsafeMutableBytes { dst in
                                    cu_zstd_stream_step(stream, src.baseAddress, input.count, &position,
                                                        dst.baseAddress, chunkSize, &written)
                                }
                            }
                            guard rc != UInt.max else { return false }
                            if !drainingEOF && position == previous && written == 0 && rc != 0 { return false }
                            total += written
                            guard total <= 256 * 1024 * 1024 else { return false }
                            if written > 0 {
                                let chunk = output.withUnsafeBytes { raw -> Data in
                                    guard let base = raw.baseAddress else { return Data() }
                                    return Data(bytes: base, count: written)
                                }
                                consume(chunk)
                            }
                            remaining = Int(rc)
                            drainedFull = (written == chunkSize)
                            if drainingEOF && written == 0 { shouldBreak = true }
                            return true
                        }
                        if !stepOK { return false }
                        if shouldBreak { break }
                    }
                    return true
                }
                if !ok { return false }
            }
            return sawInput && remaining == 0
        } catch { return false }
    }

    private static func loadState(at path: String, legacyStatePath: String? = nil) -> (state: State, migrated: Bool) {
        if path == defaultStatePath, let s = cache { return (s, false) }
        // v3 及更旧状态直接作废（整体重扫），不尝试迁移：record 管线字段必须全量重建
        if let data = FileManager.default.contents(atPath: path),
           let s = try? JSONDecoder().decode(State.self, from: data), s.version == 5 {
            if path == defaultStatePath { cache = s }
            return (s, false)
        }
        // Preserve the v4 snapshot for rollback. Mark migrated entries needsRebuild = true
        // so readable files rebuild timedOutput while unavailable files retain their old totals.
        let legacyPath = legacyStatePath ?? (path == defaultStatePath
            ? NSHomeDirectory() + "/Library/Application Support/CodexUsage/scan-state.json"
            : nil)
        if let legacyPath = legacyPath,
           let data = FileManager.default.contents(atPath: legacyPath),
           var legacy = try? JSONDecoder().decode(State.self, from: data), legacy.version == 4 {
            legacy.version = 5
            for key in Array(legacy.files.keys) {
                guard var entry = legacy.files[key] else { continue }
                for day in Array(entry.recordDaysByModel.keys) {
                    guard var models = entry.recordDaysByModel[day] else { continue }
                    for model in Array(models.keys) {
                        guard var values = models[model], values.count == 14 else { continue }
                        values[1] = 0
                        for i in 6..<14 { values[i] = 0 }
                        values.append(0)
                        models[model] = values
                    }
                    entry.recordDaysByModel[day] = models
                }
                entry.needsRebuild = true
                legacy.files[key] = entry
            }
            return (legacy, true)
        }
        return (State(), false)
    }

    private static func saveState(_ s: State, to path: String) -> Bool {
        guard let data = try? JSONEncoder().encode(s) else { return false }
        // 复用凭据链的原子写：UUID 临时名 + rename + 仅所有者权限
        // （状态文件含会话绝对路径与逐文件聚合，不应给其他用户留读面）
        do {
            try AtomicJSONFile.replace(data, at: path)
            if path == defaultStatePath { cache = s }
            return true
        } catch {
            NSLog("[CodexUsage] TokenScanner saveState failed at %@: %@", path, error.localizedDescription)
            return false
        }
    }
}

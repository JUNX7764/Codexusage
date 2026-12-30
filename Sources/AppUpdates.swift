import AppKit

// 从应用直接启动更新子进程，保留 TCC 的责任应用归属。
// nohup 与独立的临时脚本确保应用退出换包后，子进程仍能完成更新或回滚。
// 进度在下拉面板内原位展示（更新按钮变进度行），不弹独立窗口、不抢占焦点：
// 任务与 UI 解耦，关闭面板不影响更新，重开面板时根据这里的状态恢复进度行；
// 失败另用 alert 兜底，因为那一刻面板可能已经关闭。
@MainActor
final class UpdateProgressController: NSObject {
    static let shared = UpdateProgressController()
    static let didChangeNotification = Notification.Name("CodexUsage.UpdateProgress.didChange")

    enum Phase: Equatable {
        case idle, preparing, downloading, verifying, staging, installing, finished, failed
    }

    private(set) var phase: Phase = .idle
    private(set) var fraction: Double = 0   // 仅 downloading 阶段有意义，0–100
    /// 进行中（含安装重启阶段）；失败/结束后恢复为可点击的更新按钮
    var isActive: Bool { [.preparing, .downloading, .verifying, .staging, .installing].contains(phase) }
    var statusLine: String {
        switch phase {
        case .idle: return ""
        case .preparing: return "正在准备更新…"
        case .downloading: return "正在下载更新… \(Int(fraction))%"
        case .verifying: return "正在校验更新…"
        case .staging: return "正在准备安装…"
        case .installing: return "正在安装并重启…"
        case .finished: return "更新完成，正在重启…"
        case .failed: return "更新失败"
        }
    }
    /// 安装阶段的重启预告：用户需要知道应用即将自己退出，不是异常消失
    var detailLine: String? {
        if phase == .installing { return "应用将自动退出并重启，无需手动操作" }
        return isActive && isTakingLong ? "更新仍在进行中" : nil
    }

    private static let slowUpdateInterval: TimeInterval = 10 * 60
    private var isTakingLong = false
    private static let percentRegex = try? NSRegularExpression(pattern: #"([0-9]+(?:\.[0-9]+)?)%"#)

    private var timer: Timer?
    private var directory: URL?
    private var process: Process?
    private var startedAtUptime: TimeInterval?

    func start(script: String, targetTag: String, appPath: String) {
        guard !isActive else { return }   // 进度行已替换按钮，这里再兜底防重入
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("usage-update-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            directory = dir
            let copiedScript = dir.appendingPathComponent("update.sh")
            try FileManager.default.copyItem(atPath: script, toPath: copiedScript.path)
            let wrapper = dir.appendingPathComponent("run.sh")
            let wrapperText = """
            #!/bin/bash
            cd "$1" || exit 1
            export UPDATE_PROGRESS_FILE="$1/progress"
            /bin/bash "$1/update.sh" "$2" "$3" > "$1/log" 2>&1
            result=$?
            # 先写临时文件再 mv：轮询方读到空 result 不会误判为失败
            printf '%s' "$result" > "$1/.result.tmp"
            /bin/mv "$1/.result.tmp" "$1/result"
            # 与应用内的阶段判断一致，只有换包阶段才由脚本提示失败，避免重复弹窗。
            if [ "$result" -ne 0 ] && /usr/bin/grep -Eq '^==> [45]/5 ' "$1/log"; then
                detail=$(/usr/bin/grep '!!' "$1/log" | /usr/bin/tail -1)
                /usr/bin/osascript - "${detail:-更新未完成，请查看日志。}" "$1/log" <<'APPLESCRIPT' >/dev/null 2>&1
            on run argv
                display dialog ((item 1 of argv) & return & return & "日志：" & (item 2 of argv)) with title "更新失败" buttons {"好"} default button 1 with icon caution
            end run
            APPLESCRIPT
            fi
            if [ "$result" -eq 0 ]; then /bin/sleep 5; /bin/rm -rf "$1"; fi
            exit "$result"
            """
            try wrapperText.write(to: wrapper, atomically: true, encoding: .utf8)
            phase = .preparing
            isTakingLong = false
            fraction = 0
            notify()
            let launch = Process()
            launch.executableURL = URL(fileURLWithPath: "/usr/bin/nohup")
            launch.arguments = ["/bin/bash", wrapper.path, dir.path, targetTag, appPath]
            launch.currentDirectoryURL = dir
            launch.standardInput = FileHandle.nullDevice
            launch.standardOutput = FileHandle.nullDevice; launch.standardError = FileHandle.nullDevice
            launch.terminationHandler = { [weak self] terminated in
                DispatchQueue.main.async { [weak self] in
                    self?.handleProcessTermination(terminated)
                }
            }
            try launch.run()
            process = launch
            startedAtUptime = ProcessInfo.processInfo.systemUptime
            timer = MainEvents.timer(0.25, repeats: true, mode: .common) { [weak self] in
                self?.refresh()
            }
        } catch {
            finishError("无法启动更新，请稍后重试。")
        }
    }

    static func hasLogMarker(_ marker: String, in log: String) -> Bool {
        log.split(whereSeparator: \.isNewline).contains { $0.hasPrefix(marker) }
    }

    static func parsePhase(log: String, progress: String?) -> (phase: Phase, fraction: Double?)? {
        if hasLogMarker("==> 4/5 ", in: log) || hasLogMarker("==> 5/5 ", in: log) {
            return (.installing, nil)
        }
        if hasLogMarker("==> 3/5 ", in: log) {
            return (.staging, nil)
        }
        if hasLogMarker("==> 2/5 ", in: log) {
            return (.verifying, nil)
        }
        if hasLogMarker("==> 下载 ", in: log) {
            var value: Double?
            if let text = progress, !text.isEmpty, let regex = Self.percentRegex {
                let tail = text.count > 512 ? String(text.suffix(512)) : text
                if let match = regex.matches(in: tail, range: NSRange(tail.startIndex..., in: tail)).last,
                   let range = Range(match.range(at: 1), in: tail) {
                    if let percent = Double(tail[range]), (0...100).contains(percent) { value = percent }
                }
            }
            return (.downloading, value)
        }
        return nil
    }

    private static func readTail(of url: URL, maxBytes: Int = 512) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let end = (try? handle.seekToEnd()) ?? 0
        let start = end > UInt64(maxBytes) ? end - UInt64(maxBytes) : 0
        try? handle.seek(toOffset: start)
        guard let data = try? handle.readToEnd(), !data.isEmpty else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private func handleProcessTermination(_ terminated: Process) {
        guard process === terminated else { return }
        process = nil
        guard isActive else { return }
        refresh()
        guard isActive else { return }
        finishError("更新进程异常退出（退出码 \(terminated.terminationStatus)），请查看日志。")
    }

    private func notify() {
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }

    private func setPhase(_ newPhase: Phase, fraction newFraction: Double? = nil) {
        let changed = phase != newPhase || (newFraction.map { $0 != fraction } ?? false)
        phase = newPhase
        if let newFraction = newFraction { fraction = newFraction }
        if changed { notify() }
    }

    private func refresh() {
        guard let dir = directory else { return }
        let log = (try? String(contentsOf: dir.appendingPathComponent("log"), encoding: .utf8)) ?? ""
        let progress = Self.hasLogMarker("==> 下载 ", in: log)
            ? Self.readTail(of: dir.appendingPathComponent("progress"), maxBytes: 512)
            : nil
        if let parsed = Self.parsePhase(log: log, progress: progress) {
            setPhase(parsed.phase, fraction: parsed.fraction)
        }
        if let result = try? String(contentsOf: dir.appendingPathComponent("result"), encoding: .utf8) {
            let code = result.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !code.isEmpty else { return }   // result 尚未写完整，下轮再读
            timer?.invalidate(); timer = nil
            process = nil
            startedAtUptime = nil
            if code == "0" {
                // 正常路径下旧进程已被脚本替换重启，走不到这里；兜底停止轮询
                directory = nil
                setPhase(.finished)
            } else if Self.hasLogMarker("==> 4/5 ", in: log) || Self.hasLogMarker("==> 5/5 ", in: log) {
                // 停机/换包阶段失败由 wrapper 弹系统对话框兜底（那一刻本进程可能已被替换），
                // 这里只恢复面板按钮状态，不重复弹模态框
                directory = nil
                setPhase(.failed)
            } else {
                let detail = log.components(separatedBy: .newlines).last(where: { $0.contains("!!") }) ?? "更新未完成，请查看日志。"
                finishError(detail.replacingOccurrences(of: "!! ", with: ""))
            }
            return
        }
        // 下载重试和自检加起来可能超过十分钟。脚本仍在运行时保持防重入，
        // 等待 result 或子进程退出回调，避免同时启动两个换包流程。
        if !isTakingLong, let startedAt = startedAtUptime,
           ProcessInfo.processInfo.systemUptime - startedAt >= Self.slowUpdateInterval {
            isTakingLong = true
            notify()
        }
    }

    private func finishError(_ detail: String) {
        timer?.invalidate(); timer = nil
        process = nil
        startedAtUptime = nil
        phase = .failed
        notify()   // 先恢复面板里的更新按钮，再模态弹窗
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert(); alert.messageText = "更新失败"; alert.informativeText = detail
        if let dir = directory { alert.informativeText += "\n\n日志：\(dir.appendingPathComponent("log").path)" }
        alert.addButton(withTitle: "好"); alert.runModal()
        directory = nil
    }

    /// 视觉预览专用：不启动子进程，仅呈现进行中的进度行。
    func simulateForPreview(phase previewPhase: Phase, fraction previewFraction: Double) {
        phase = previewPhase
        fraction = previewFraction
    }
}

/// 下拉面板内的更新进度行：原位替换「新版本可用」按钮。
/// 自身订阅进度通知刷新文本与进度条，避免每 0.25s 重建整个面板；
/// 面板关闭后重开，rebuildContent 会新建本行并同步到当前进度。
final class UpdateProgressRowView: NSView {
    private let status = PanelUI.label("", size: 12, weight: .semibold, wrapping: false)
    private let detail = PanelUI.label("", size: 10, color: .secondaryLabelColor)
    private let bar = NSProgressIndicator()
    private var lastPhase: UpdateProgressController.Phase?
    private var observer: NSObjectProtocol?
    var onHeightMayChange: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        bar.style = .bar
        bar.translatesAutoresizingMaskIntoConstraints = false
        let stack = PanelUI.stack(spacing: 6)
        PanelUI.addFullWidth(status, to: stack)
        PanelUI.addFullWidth(bar, to: stack)
        PanelUI.addFullWidth(detail, to: stack)
        addSubview(stack)
        PanelUI.pin(stack, to: self)
        observer = MainEvents.observe(.default, UpdateProgressController.didChangeNotification) { [weak self] in
            self?.sync()
        }
        sync()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    isolated deinit {
        if let observer = observer { NotificationCenter.default.removeObserver(observer) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { sync() } else { bar.stopAnimation(nil) }
    }

    private func sync() {
        let controller = UpdateProgressController.shared
        let wasHidden = detail.isHidden
        if let lastPhase, lastPhase != controller.phase {
            PanelMotion.enter(status, down: 2)
        }
        lastPhase = controller.phase
        status.stringValue = controller.statusLine
        detail.stringValue = controller.detailLine ?? ""
        detail.isHidden = controller.detailLine == nil
        if controller.phase == .downloading {
            if bar.isIndeterminate { bar.stopAnimation(nil) }
            bar.isIndeterminate = false
            bar.minValue = 0; bar.maxValue = 100
            bar.doubleValue = controller.fraction
        } else {
            if !bar.isIndeterminate { bar.isIndeterminate = true }
            if controller.isActive, PanelMotion.enabled, window != nil {
                bar.startAnimation(nil)
            } else { bar.stopAnimation(nil) }
        }
        if wasHidden != detail.isHidden {
            onHeightMayChange?()
        }
    }
}

// MARK: - 版本与更新检查（成熟项目惯例，Sparkle 生态同款语义：只认 GitHub Release，
// 不认 main 分支 commit——日常 push 与用户无关，发布了更高版本才提示。
// build.sh 打包时写 Info.plist 自定义键；就地更新脚本随包内置，见 Resources/update.sh）

/// build.sh 将 git describe 写入产物 Info.plist 的 CUBuildVersion。
/// 裸二进制缺少该键时显示 unknown，并禁用更新检查。
enum BuildInfo {
    static let version = (Bundle.main.infoDictionary?["CUBuildVersion"] as? String) ?? "unknown"
}

/// 更新判定的纯逻辑：Release 版本号比较（--self-test 覆盖）。
/// 提示的唯一触发条件是「GitHub 发布了更高版本的 Release」；commit hash 回答的是
/// 「分支动没动」，不代表存在可安装的新版本。
enum UpdateCheck {
    static let apiURL = URL(string: "https://api.github.com/repos/JUNX7764/Codexusage/releases?per_page=20")!
    static let repositoryURL = URL(string: "https://github.com/JUNX7764/Codexusage")!
    static let releasesPage = repositoryURL.appendingPathComponent("releases", isDirectory: false)
    /// GitHub 匿名限额 60 次/小时/IP，30 分钟一查仅 2 次/小时；ETag/304 条件请求不耗配额
    static let interval: TimeInterval = 30 * 60

    /// 版本号归一化：v1.0.1 / v1.0.1-3-gabc / v1.0.1-dirty → [1, 0, 1]；
    /// 破折号后缀（预发布/dirty/git describe 尾巴）丢弃，任一段非数字视为无法比较
    static func normalized(_ v: String) -> [Int]? {
        var core = v.trimmingCharacters(in: .whitespaces).lowercased()
        guard !core.isEmpty else { return nil }
        if core.hasPrefix("v") { core.removeFirst() }
        if let dash = core.firstIndex(of: "-") { core = String(core[..<dash]) }
        guard !core.isEmpty else { return nil }
        var parts: [Int] = []
        for seg in core.split(separator: ".", omittingEmptySubsequences: false) {
            guard !seg.isEmpty, seg.utf8.allSatisfy({ (48...57).contains($0) }),
                  let n = Int(seg) else { return nil }
            parts.append(n)
        }
        return parts.count >= 2 ? parts : nil
    }

    /// 已装版本是否低于远端 Release 版本。任一侧无法解析（unknown / 裸二进制 / 非法 tag）
    /// = 不提示；逐段数值比较（1.10 > 1.9），短侧补 0（1.2 == 1.2.0）
    static func isOutdated(local: String, remote: String) -> Bool {
        guard var l = normalized(local), var r = normalized(remote) else { return false }
        if l.count < r.count { l.append(contentsOf: repeatElement(0, count: r.count - l.count)) }
        if r.count < l.count { r.append(contentsOf: repeatElement(0, count: l.count - r.count)) }
        for i in 0..<l.count where l[i] != r[i] {
            return l[i] < r[i]
        }
        return false
    }

    /// 选出语义版本号最高的可安装 Release；空 Release 或附件上传不完整时跳过，
    /// 与 update.sh 选择同一个可安装版本，避免提示后下载 404 或被旧分支补丁覆盖。
    static func latestDownloadableRelease(in releases: [[String: Any]]) -> (tag: String, notes: String)? {
        var best: (tag: String, notes: String)?
        for release in releases {
            guard let tag = release["tag_name"] as? String,
                  tag.range(of: "^v?[0-9]+(\\.[0-9]+)+$", options: .regularExpression) != nil,
                  normalized(tag) != nil,
                  release["draft"] as? Bool != true, release["prerelease"] as? Bool != true
            else { continue }
            let assets = release["assets"] as? [[String: Any]] ?? []
            func ready(_ name: String) -> Bool {
                let matches = assets.filter { $0["name"] as? String == name }
                guard matches.count == 1, let asset = matches.first else { return false }
                if let state = asset["state"], state as? String != "uploaded" { return false }
                if let size = asset["size"], !(size is NSNumber) || (CodexNumber.nonnegativeInteger(size) ?? 0) == 0 { return false }
                let expected = "\(releasesPage.absoluteString)/download/\(tag)/\(name)"
                return asset["browser_download_url"] as? String == expected
            }
            guard ready("CodexUsage.zip"), ready("CodexUsage.zip.sha256") else { continue }
            if let current = best {
                if isOutdated(local: current.tag, remote: tag) {
                    best = (tag, release["body"] as? String ?? "")
                }
            } else {
                best = (tag, release["body"] as? String ?? "")
            }
        }
        return best
    }

    static func latestDownloadableTag(in releases: [[String: Any]]) -> String? {
        latestDownloadableRelease(in: releases)?.tag
    }

    static func displayNotes(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "本版本暂未提供详细更新说明" }
        return trimmed.components(separatedBy: .newlines).map { line in
            var value = line
            if let range = value.range(of: #"^#{1,6}\s+"#, options: .regularExpression) { value.removeSubrange(range) }
            if let range = value.range(of: #"^\s*[-*]\s+"#, options: .regularExpression) { value.replaceSubrange(range, with: "• ") }
            return value.replacingOccurrences(of: "**", with: "")
        }.joined(separator: "\n")
    }
}

/// 更新检查状态：低频匿名请求 GitHub，失败静默保留旧结论（不打扰主刷新，也不弹任何东西）。
/// 状态只在主线程读写（回调统一 dispatch 回主线程），无需加锁。
@MainActor
final class UpdateChecker {
    enum Result { case current, available, failed, unknownVersion }
    static let shared = UpdateChecker()
    private(set) var available = false
    private(set) var availableTag: String?
    private(set) var releaseNotes = ""
    private static let failureCooldown: TimeInterval = 60
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 25
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config)
    }()
    private var etag: String?
    private var lastCheck: Date?
    private var lastFailure: Date?
    private var inFlight = false
    private var lastResult: Result = .failed
    private var completions: [(Result) -> Void] = []

    func check(force: Bool = false, completion: @escaping (Result) -> Void = { _ in }) {
        if inFlight { completions.append(completion); return }
        let now = Date()
        if !force {
            if let last = lastCheck, now.timeIntervalSince(last) < UpdateCheck.interval {
                completion(lastResult)
                return
            }
            if let failedAt = lastFailure, now.timeIntervalSince(failedAt) < Self.failureCooldown {
                completion(lastResult)
                return
            }
        }
        completions.append(completion)
        inFlight = true
        var req = URLRequest(url: UpdateCheck.apiURL, timeoutInterval: 15)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("CodexUsage/1.0 (menubar; update check)", forHTTPHeaderField: "User-Agent")
        if let etag = etag { req.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        Self.session.dataTask(with: req) { [weak self] data, resp, err in
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.inFlight = false
                let http = resp as? HTTPURLResponse
                var result: Result = .failed
                if err == nil, http?.statusCode == 304, self.etag != nil {
                    self.lastCheck = Date()
                    self.lastFailure = nil
                    result = UpdateCheck.normalized(BuildInfo.version) == nil ? .unknownVersion : (self.available ? .available : .current)
                } else if err == nil, let data = data, http?.statusCode == 200,
                          let releases = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] {
                    self.lastCheck = Date()
                    self.lastFailure = nil
                    if UpdateCheck.normalized(BuildInfo.version) == nil {
                        result = .unknownVersion
                    } else if let release = UpdateCheck.latestDownloadableRelease(in: releases) {
                        let tag = release.tag
                        self.releaseNotes = release.notes
                        self.available = UpdateCheck.isOutdated(local: BuildInfo.version, remote: tag)
                        self.availableTag = self.available ? tag : nil
                        result = self.available ? .available : .current
                    } else {
                        // 没有附件齐全的 Release：检查本身成功，结论为无可安装更新
                        self.available = false
                        self.availableTag = nil
                        self.releaseNotes = ""
                        result = .current
                    }
                    self.etag = http?.value(forHTTPHeaderField: "ETag")
                } else {
                    // 失败不推进 lastCheck，仅使用 60s 短冷却，避免开机瞬时断网抑制更新检查 30 分钟
                    self.lastFailure = Date()
                }
                self.lastResult = result
                let callbacks = self.completions
                self.completions.removeAll()
                callbacks.forEach { $0(result) }
            }
        }.resume()
    }
}

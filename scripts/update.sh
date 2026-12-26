#!/bin/bash
# CodexUsage 就地更新：下载并验证 Release，暂存成功后换包；启动失败恢复旧版本。
set -euo pipefail

REPO="JUNX7764/Codexusage"
API_URL="https://api.github.com/repos/${REPO}/releases?per_page=20"
APP_NAME="CodexUsage.app"
EXECUTABLE="CodexUsage"
LABEL="com.local.codex-usage"
MYUID="$(id -u)"
AGENT_PLIST="$HOME/Library/LaunchAgents/${LABEL}.plist"

TMP=""
WORK=""
BACKUP=""
INSTALLED=""
AGENT=0
LOADED=0
BOOTSTRAPPED=0
STOPPED=0
SUCCESS=0
NEW_VERSION=""
[ "$#" -eq 2 ] || { echo "!! 需要目标版本和当前应用路径"; exit 1; }
TARGET_TAG="$1"
INSTALLED="$2"
[[ "$TARGET_TAG" =~ ^v?[0-9]+(\.[0-9]+)+$ ]] || { echo "!! 目标版本无效"; exit 1; }
[ -d "$INSTALLED" ] && [ "$(basename "$INSTALLED")" = "$APP_NAME" ] || { echo "!! 应用路径无效"; exit 1; }
INSTALLED="$(cd "$(dirname "$INSTALLED")" && pwd -P)/${APP_NAME}"
BINARY="${INSTALLED}/Contents/MacOS/${EXECUTABLE}"
[ -x "$BINARY" ] || { echo "!! 当前应用缺少可执行文件"; exit 1; }
# 从下载目录直接运行的应用会被 Gatekeeper 挂载到只读的 App Translocation 位置，
# 暂存与换包必然失败；在联网下载前就给出可操作的指引。
case "$INSTALLED" in
    *"/AppTranslocation/"*) echo "!! ${APP_NAME} 正在从临时位置运行（App Translocation），无法原地更新。请退出应用，把它拖入「应用程序」文件夹后重新打开再更新"; exit 1 ;;
esac
TMP="$(mktemp -d)" || { echo "!! 无法创建下载临时目录，已中止"; exit 1; }

# 仅匹配实际可执行路径；遇到同名的其他副本时中止，绝不按名称杀进程。
processes() { ps -axo pid=,comm=; }
target_pids() {
    while read -r pid command; do
        case "$command" in "$BINARY") echo "$pid";; esac
    done < <(processes)
}
other_copy_running() {
    while read -r pid command; do
        case "$command" in
          "$BINARY") ;;
          *"/${EXECUTABLE}") return 0;;
        esac
    done < <(processes)
    return 1
}
stop_target() {
    local pid
    while read -r pid; do [ -z "$pid" ] || kill "$pid" 2>/dev/null || true; done < <(target_pids)
}
version_newer() {
    /usr/bin/osascript -l JavaScript - "$1" "$2" <<'JXA'
function run(a) {
  function parts(s) { let m = /^v?(\d+(?:\.\d+)+)(?:-.+)?$/.exec(s); return m ? m[1].split('.').map(Number) : null; }
  let n = parts(a[0]), o = parts(a[1]); if (!n || !o) return 'no';
  for (let i = 0; i < Math.max(n.length, o.length); i++) {
    let x = n[i] || 0, y = o[i] || 0; if (x !== y) return x > y ? 'yes' : 'no';
  }
  return 'no';
}
JXA
}

# 返回码区分未注册与已注册；后者即使无法解析 program 也不能当作空闲。
loaded_program() {
    local info
    info="$(launchctl print "gui/${MYUID}/${LABEL}" 2>/dev/null)" || return 1
    awk '/^[[:space:]]*program = / { sub(/^[[:space:]]*program = /, ""); print; exit }' <<< "$info"
}

start_and_wait() {
    local mode="${1:-update}" program=""
    if [ "$AGENT" = 1 ]; then
        if [ "$mode" = rollback ] && program="$(loaded_program)" && [ "$program" != "$BINARY" ]; then
            echo "!! 旧包已恢复；同名 LaunchAgent 不属于目标应用或路径不明，未重启"
            return 1
        fi
        if launchctl bootstrap "gui/${MYUID}" "$AGENT_PLIST"; then
            BOOTSTRAPPED=1
        elif [ "$mode" = rollback ] && ! loaded_program >/dev/null && ! other_copy_running; then
            # 仅在旧包恢复后临时直接启动，不修改用户的自启偏好，也不让新版本绕过启动验证。
            echo "!! LaunchAgent 加载失败，尝试直接启动已恢复的旧版本"
            if [ -z "$(target_pids)" ]; then open -n "$INSTALLED" || return 1; fi
        else
            echo "!! LaunchAgent 加载失败，无法启动应用"
            return 1
        fi
    else
        open -n "$INSTALLED" || { echo "!! 应用启动命令失败"; return 1; }
    fi
    local pids="" first_pid=""
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        # 全量捕获后取首行：head 提前退出会触发 pipefail 下的 SIGPIPE 中断
        pids="$(target_pids)" || pids=""
        first_pid="${pids%%$'\n'*}"
        if [ -n "$first_pid" ]; then
            sleep 2
            # 同一 PID 持续存活才算稳定驻留：崩溃循环型坏版本会被 launchd 反复拉起、
            # pid 不断更替，仅检查“有进程”会把这种版本误判成功并删掉旧版备份
            pids="$(target_pids)" || pids=""
            if [ "${pids%%$'\n'*}" = "$first_pid" ]; then
                return 0
            fi
        else
            sleep 1
        fi
    done
    echo "!! ${EXECUTABLE} 启动后未稳定驻留"
    return 1
}

rollback() {
    echo "==> 更新失败，恢复旧版本"
    set +e
    if [ "$BOOTSTRAPPED" = 1 ] && [ "$(loaded_program)" = "$BINARY" ]; then
        launchctl bootout "gui/${MYUID}/${LABEL}" >/dev/null 2>&1
    fi
    stop_target
    sleep 1
    if [ -d "$BACKUP" ]; then
        if [ -d "$INSTALLED" ]; then
            mv "$INSTALLED" "$WORK/failed" || {
                echo "!! 无法移开启动失败的新版本，备份保留在：${BACKUP}"
                return 1
            }
        fi
        mv "$BACKUP" "$INSTALLED" || {
            echo "!! 旧包恢复失败，备份保留在：${BACKUP}"
            return 1
        }
    fi
    start_and_wait rollback
}

on_exit() {
    local rc=$?
    trap - EXIT
    if [ "$rc" -ne 0 ] && [ "$STOPPED" = 1 ] && [ "$SUCCESS" = 0 ]; then
        rollback || rc=$?
    fi
    rm -rf "$TMP"
    if [ -n "$WORK" ]; then
        if [ -n "$BACKUP" ] && [ -e "$BACKUP" ]; then
            echo "!! 更新备份保留在：${BACKUP}"
        else
            rm -rf "$WORK"
        fi
    fi
    exit "$rc"
}
trap on_exit EXIT

echo "==> 1/5 查找并下载最新可安装 Release"
# 不假设 releases/latest 一定带附件：人工建 Release 或上传中断时会留下空 Release。
# 用 macOS 自带 JXA 解析 GitHub JSON，跳过 draft/prerelease 及 ZIP/SHA256 不完整的条目。
if ! curl -fsSL --max-time 60 \
    -H 'Accept: application/vnd.github+json' -H 'User-Agent: CodexUsage-Updater' \
    -o "${TMP}/releases.json" "$API_URL"; then
    echo "!! Release 信息获取失败（网络异常或 GitHub 限流），请稍后重试"
    exit 1
fi
if ! SELECTION="$(/usr/bin/osascript -l JavaScript - "${TMP}/releases.json" "$EXECUTABLE" "$TARGET_TAG" <<'JXA'
function run(argv) {
    const text = $.NSString.stringWithContentsOfFileEncodingError(argv[0], $.NSUTF8StringEncoding, null);
    if (!text) { return ""; }
    const releases = JSON.parse(text.js);
    if (!Array.isArray(releases)) { return ""; }
    const zipName = argv[1] + ".zip";
    for (const release of releases) {
        if (release.tag_name !== argv[2] || release.draft || release.prerelease || !Array.isArray(release.assets)) { continue; }
        function ready(name) {
            const matches = release.assets.filter(a => a && a.name === name);
            if (matches.length !== 1) { return null; }
            const asset = matches[0];
            if ("state" in asset && asset.state !== "uploaded") { return null; }
            if ("size" in asset && !(Number.isInteger(asset.size) && asset.size > 0)) { return null; }
            return asset;
        }
        const zip = ready(zipName);
        const checksum = ready(zipName + ".sha256");
        if (zip && checksum && typeof release.tag_name === "string") {
            return [zip.browser_download_url, checksum.browser_download_url, release.tag_name].join("\t");
        }
    }
    return "";
}
JXA
)"; then
    echo "!! Release 信息解析失败，已中止"
    exit 1
fi
if [ -z "$SELECTION" ]; then
    echo "!! 没有找到 ZIP 和 SHA256 齐全的 Release，已中止"
    exit 1
fi
IFS=$'\t' read -r ZIP_URL SHA256_URL RELEASE_TAG <<< "$SELECTION"
case "$ZIP_URL" in
    "https://github.com/${REPO}/releases/download/${TARGET_TAG}/${EXECUTABLE}.zip") ;;
    *) echo "!! Release 返回了非预期的 ZIP 地址，已中止"; exit 1 ;;
esac
case "$SHA256_URL" in
    "https://github.com/${REPO}/releases/download/${TARGET_TAG}/${EXECUTABLE}.zip.sha256") ;;
    *) echo "!! Release 返回了非预期的 SHA256 地址，已中止"; exit 1 ;;
esac
echo "==> 下载 ${RELEASE_TAG}（${ZIP_URL}）"
DOWNLOAD_PROGRESS=--silent
if [ -n "${UPDATE_PROGRESS_FILE:-}" ]; then
    DOWNLOAD_PROGRESS=--progress-bar
fi
if ! curl -fL "$DOWNLOAD_PROGRESS" --retry 2 --retry-delay 2 --max-time 180 -o "${TMP}/CodexUsage.zip" "$ZIP_URL" 2>"${UPDATE_PROGRESS_FILE:-/dev/null}"; then
    echo "!! 发布包下载失败，请稍后重试"
    exit 1
fi

echo "==> 2/5 校验发布包"
# SHA256 校验：release.sh 随包上传 CodexUsage.zip.sha256，缺失或不匹配即中止
if ! curl -fsSL --max-time 60 -o "${TMP}/CodexUsage.zip.sha256" "$SHA256_URL"; then
    echo "!! 校验文件下载失败（Release 缺少 SHA256 或网络异常），已中止"
    exit 1
fi
# 与 release.sh 生成的单行清单逐字节对照。只计算本次 ZIP，不让清单选择校验对象。
if ! (cd "$TMP" && shasum -a 256 CodexUsage.zip | cmp -s - CodexUsage.zip.sha256); then
    echo "!! 发布包 SHA256 校验失败，已中止"
    exit 1
fi
if ! unzip -q -o "${TMP}/CodexUsage.zip" -d "$TMP"; then
    echo "!! 发布包解压失败，已中止"
    exit 1
fi
NEW_APP="${TMP}/${APP_NAME}"
NEW_BINARY="${NEW_APP}/Contents/MacOS/${EXECUTABLE}"
if [ ! -x "$NEW_BINARY" ]; then
    echo "!! 发布包内容异常（缺可执行文件）"
    exit 1
fi
if ! NEW_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CUBuildVersion' "${NEW_APP}/Contents/Info.plist")"; then
    echo "!! 发布包缺少构建版本"
    exit 1
fi
[ "$NEW_VERSION" = "$TARGET_TAG" ] || { echo "!! 发布包构建版本与目标不符"; exit 1; }
for bundle in "$NEW_APP" "$INSTALLED"; do
    BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$bundle/Contents/Info.plist")" || { echo "!! 应用缺少身份标识"; exit 1; }
    [ "$BUNDLE_ID" = "$LABEL" ] || { echo "!! 应用身份标识不符"; exit 1; }
    BUNDLE_EXECUTABLE="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$bundle/Contents/Info.plist")" || { echo "!! 应用缺少可执行文件声明"; exit 1; }
    [ "$BUNDLE_EXECUTABLE" = "$EXECUTABLE" ] || { echo "!! 应用可执行文件声明不符"; exit 1; }
done
OLD_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CUBuildVersion' "${INSTALLED}/Contents/Info.plist")" || { echo "!! 当前应用缺少构建版本"; exit 1; }
[ "$(version_newer "$NEW_VERSION" "$OLD_VERSION")" = yes ] || { echo "!! 目标版本必须高于当前应用"; exit 1; }
if ! codesign --verify --deep --strict "$NEW_APP"; then
    echo "!! 新版本签名校验未通过，已中止"
    exit 1
fi
# 新版自检限时 120 秒。只终止此处创建的子进程，不中断现有应用。
"$NEW_BINARY" --self-test &
SELF_TEST_PID=$!
SELF_TEST_RC=0
for _ in $(seq 1 120); do
    kill -0 "$SELF_TEST_PID" 2>/dev/null || break
    sleep 1
done
if kill -0 "$SELF_TEST_PID" 2>/dev/null; then
    kill "$SELF_TEST_PID" 2>/dev/null || true
    sleep 1
    if kill -0 "$SELF_TEST_PID" 2>/dev/null; then kill -KILL "$SELF_TEST_PID" 2>/dev/null || true; fi
    wait "$SELF_TEST_PID" 2>/dev/null || true
    echo "!! 新版本离线自检超时（120 秒未完成），已中止"
    exit 1
fi
wait "$SELF_TEST_PID" || SELF_TEST_RC=$?
if [ "$SELF_TEST_RC" -ne 0 ]; then
    echo "!! 新版本离线自检未通过，已中止"
    exit 1
fi

if other_copy_running; then
    echo "!! 检测到另一应用副本正在运行，已中止"
    exit 1
fi
# plist 是用户自启偏好；已加载作业仅决定是否需要停止。
if [ -f "$AGENT_PLIST" ]; then
    AGENT_BINARY="$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:0' "$AGENT_PLIST" 2>/dev/null || true)"
    [ "$AGENT_BINARY" = "$BINARY" ] || { echo "!! LaunchAgent 指向另一副本，已中止"; exit 1; }
    AGENT=1
fi
if LOADED_BINARY="$(loaded_program)"; then
    [ "$LOADED_BINARY" = "$BINARY" ] || { echo "!! 已加载的 LaunchAgent 指向另一副本或无法确认，已中止"; exit 1; }
    LOADED=1
fi

echo "==> 3/5 在安装位置旁暂存新版本"
WORK="$(mktemp -d "$(dirname "$INSTALLED")/.${APP_NAME}.update.XXXXXX")" || { echo "!! 无法在应用旁创建暂存目录（磁盘空间或位置权限不足），已中止"; exit 1; }
STAGE="${WORK}/new/${APP_NAME}"
BACKUP="${WORK}/old/${APP_NAME}"
mkdir -p "$(dirname "$STAGE")" "$(dirname "$BACKUP")"
if ! cp -R "$NEW_APP" "$STAGE"; then
    echo "!! 暂存新版本失败（磁盘空间或权限不足），已中止"
    exit 1
fi
[ -x "${STAGE}/Contents/MacOS/${EXECUTABLE}" ] || { echo "!! 暂存后的新版本内容异常，已中止"; exit 1; }
# 拷贝过程可能丢元数据：暂存副本复验一次签名，再进入停机换包
if ! codesign --verify --deep --strict "$STAGE"; then
    echo "!! 暂存后的新版本签名校验未通过，已中止"
    exit 1
fi

# 暂存期间用户可能已手动更新、修改自启或启动另一副本。仍在正常运行时就退出。
if [ "$(/usr/libexec/PlistBuddy -c 'Print :CUBuildVersion' "$INSTALLED/Contents/Info.plist")" != "$OLD_VERSION" ] ||
   other_copy_running; then
    echo "!! 暂存期间应用版本或运行副本已变化，取消换包"
    exit 1
fi
if [ -f "$AGENT_PLIST" ]; then
    [ "$AGENT" = 1 ] && [ "$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:0' "$AGENT_PLIST")" = "$BINARY" ] ||
        { echo "!! 暂存期间自启配置已变化，取消换包"; exit 1; }
elif [ "$AGENT" = 1 ]; then
    echo "!! 暂存期间自启已关闭，取消换包"
    exit 1
fi
if CURRENT_PROGRAM="$(loaded_program)"; then
    [ "$LOADED" = 1 ] && [ "$CURRENT_PROGRAM" = "$BINARY" ] ||
        { echo "!! 暂存期间 LaunchAgent 已变化，取消换包"; exit 1; }
elif [ "$LOADED" = 1 ]; then
    echo "!! 暂存期间 LaunchAgent 已停止，取消换包"
    exit 1
fi
echo "==> 4/5 停止 ${LABEL} 并切换版本"
if [ "$LOADED" = 1 ]; then
    launchctl bootout "gui/${MYUID}/${LABEL}"
fi
STOPPED=1
stop_target
sleep 1
if [ -n "$(target_pids)" ]; then
    echo "!! 旧进程仍未退出，取消换包"
    exit 1
fi
if ! mv "$INSTALLED" "$BACKUP"; then
    echo "!! 无法移动当前应用：macOS 权限或文件占用阻止了替换。旧版本仍保留在 ${INSTALLED}"
    exit 1
fi
if ! mv "$STAGE" "$INSTALLED"; then
    echo "!! 新版本移入安装位置失败，将恢复旧版本"
    exit 1
fi
if [ "$(/usr/libexec/PlistBuddy -c 'Print :CUBuildVersion' "${INSTALLED}/Contents/Info.plist")" != "$NEW_VERSION" ]; then
    echo "!! 安装后的版本校验失败"
    exit 1
fi

echo "==> 5/5 启动并检查新版本"
start_and_wait
# 新进程已通过驻留检查。清理备份失败不能再回滚到可能已被部分清理的旧包。
# EXIT 统一处理其余暂存目录，有残留备份时保留并打印位置。
SUCCESS=1
if rm -rf "$BACKUP"; then BACKUP=""; fi
echo "✅ 更新完成：${INSTALLED}（版本 ${NEW_VERSION}）"

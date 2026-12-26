#!/bin/bash
# 发布流程：本地 tag → 构建与离线测试 → 签名和资产校验 → 推 tag → 创建 Release。
set -euo pipefail

DIR="$(cd "$(dirname "$0")/.." && pwd)"
REPO="JUNX7764/Codexusage"
APP_NAME="CodexUsage.app"
EXECUTABLE="CodexUsage"
LABEL="com.local.codex-usage"
TAG="${1:-}"
TMP=""
STAGING=""
TAG_CREATED=0
TAG_PUSHED=0

on_exit() {
    local rc=$?
    trap - EXIT
    if [ -n "$TMP" ]; then rm -rf "$TMP"; fi
    if [ -n "$STAGING" ]; then rm -rf "$STAGING"; fi
    if [ "$rc" -ne 0 ] && [ "$TAG_CREATED" = 1 ] && [ "$TAG_PUSHED" = 0 ]; then
        git -C "$DIR" tag -d "$TAG" >/dev/null 2>&1 || echo "!! 请手动删除本地 tag ${TAG}"
    fi
    exit "$rc"
}
trap on_exit EXIT

if [ -z "$TAG" ]; then
    LATEST="$(git -C "$DIR" describe --tags --abbrev=0 2>/dev/null || echo 无)"
    echo "用法: $0 vX.Y.Z（当前最新 tag: ${LATEST}）"
    exit 1
fi
if [[ ! "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "!! tag 需形如 v1.2.3（只发正式版）"
    exit 1
fi

cd "$DIR"
NOTES="$DIR/release-notes/$TAG.md"
if [ ! -f "$NOTES" ] || ! LC_ALL=C grep -q '[^[:space:]]' "$NOTES"; then
    echo "!! 缺少或为空的版本说明：${NOTES}"
    exit 1
fi
# 重试前只读检查当前 Release。只有“release not found”才代表可以新建；
# 鉴权、网络错误或不完整的公开版本一律停止，不尝试覆盖下载中的资产。
plan_release() {
    if ! LC_ALL=C gh release view "$TAG" --repo "$REPO" --json body,isDraft,isPrerelease,tagName,assets \
        > "$TMP/view.json" 2> "$TMP/view.err"; then
        if [ "$(cat "$TMP/view.err")" = "release not found" ]; then echo absent; return; fi
        cat "$TMP/view.err" >&2
        return 1
    fi
    python3 - "$TMP/view.json" "$NOTES" "$TAG" "$EXECUTABLE" "${1:-}" <<'PY'
import hashlib
import json
import sys
from pathlib import Path

metadata, notes, tag, exe, local = sys.argv[1:]
release = json.loads(Path(metadata).read_text())
if release["tagName"] != tag or release["isPrerelease"] or type(release["isDraft"]) is not bool:
    sys.exit("!! Release 标签或发布类型不匹配")
if release["body"].rstrip("\n") != Path(notes).read_text().rstrip("\n"):
    sys.exit("!! 已有 Release 说明与本地文件不一致，请先核对")
required = [exe + suffix for suffix in (".dmg", ".zip", ".zip.sha256")]
existing = {a["name"]: a for a in release["assets"] if a["name"] in required}
if any(a["state"] != "uploaded" or a["size"] <= 0 for a in existing.values()):
    sys.exit("!! 已有附件未上传完整，请人工核对；不会覆盖")
missing = [name for name in required if name not in existing]
if not missing:
    print("complete-draft" if release["isDraft"] else "complete")
elif not release["isDraft"]:
    sys.exit("!! 公开 Release 缺少附件：" + ", ".join(missing) + "。请人工核对原始产物，或另发新版本；不会覆盖")
else:
    # 补单个文件也会改变一整组可下载产物。已有文件必须与本轮构建字节一致，
    # 包括 zip 校验文件；无摘要或无法重现原始资产时拒绝混用。
    if local:
        for name, asset in existing.items():
            digest = hashlib.sha256((Path(local) / name).read_bytes()).hexdigest()
            if asset.get("digest") != "sha256:" + digest:
                sys.exit("!! 草稿附件与本次产物不一致或缺少摘要：" + name + "；未上传")
    print("draft")
    print(*missing, sep="\n")
PY
}

read_plan() {
    plan_release "$@" > "$TMP/plan"
    IFS= read -r STATE < "$TMP/plan"
    case "$STATE" in
        complete) echo "==> ${TAG} 已发布且附件齐全，未更改"; exit 0 ;;
        complete-draft) echo "==> ${TAG} 草稿附件齐全，未更改，请人工核对并发布"; exit 0 ;;
    esac
}

# git diff 忽略未跟踪文件；不能让未提交的源码或版本说明进入带标签的产物。
DIRTY="$(git status --porcelain=v1 --untracked-files=all --ignore-submodules=none)"
# 编译器按文件系统枚举 Swift 文件，因此也检查被本地 ignore 的 Swift 草稿。
EXTRA_SWIFT="$(git ls-files --others -- ':(top,glob)Sources/*.swift')"
if [ -n "$DIRTY" ] || [ -n "$EXTRA_SWIFT" ]; then
    echo "!! 工作区有未提交的发布输入，请从干净检出发布" >&2
    exit 1
fi
git fetch origin main --quiet
if [ "$(git rev-parse HEAD)" != "$(git rev-parse origin/main)" ]; then
    echo "!! 本地 HEAD 与 origin/main 不一致，先 push"
    exit 1
fi

ORIGIN="$(git remote get-url origin)"
ORIGIN="${ORIGIN%.git}"
ORIGIN="${ORIGIN#https://github.com/}"
ORIGIN="${ORIGIN#git@github.com:}"
ORIGIN="${ORIGIN#ssh://git@github.com/}"
if [ "$ORIGIN" != "$REPO" ]; then
    echo "!! origin 仓库 ${ORIGIN} 与发布目标 ${REPO} 不一致"
    exit 1
fi
for expected in \
    "REPO=\"${REPO}\"" \
    "APP_NAME=\"${APP_NAME}\"" \
    "EXECUTABLE=\"${EXECUTABLE}\"" \
    "LABEL=\"${LABEL}\""; do
    if ! /usr/bin/grep -Fqx "$expected" "$DIR/scripts/update.sh"; then
        echo "!! update.sh 配置不匹配：${expected}"
        exit 1
    fi
done
# 应用内硬编码的身份常量（更新检查仓库、LaunchAgent label）同样纳入发布期校验，
# 防止脚本与应用单侧改动造成「应用检查旧仓库 / label 不一致」的静默漂移。
# 分别核对定义所在文件的赋值，入口处的旧注释或相似前缀不能代替真实配置。
if ! /usr/bin/grep -Fqx "    static let apiURL = URL(string: \"https://api.github.com/repos/${REPO}/releases?per_page=20\")!" \
        "$DIR/Sources/AppUpdates.swift"; then
    echo "!! AppUpdates.swift 更新仓库缺失或不一致，预期为 ${REPO}" >&2
    exit 1
fi
if ! /usr/bin/grep -Fqx "    private let launchAgentLabel = \"${LABEL}\"" "$DIR/Sources/AppDelegate.swift"; then
    echo "!! AppDelegate.swift 启动项标识缺失或不一致，预期为 ${LABEL}" >&2
    exit 1
fi

TMP="$(mktemp -d)"
read_plan
INITIAL_STATE="$STATE"

if git rev-parse -q --verify "refs/tags/${TAG}" >/dev/null; then
    if [ "$(git rev-parse "refs/tags/${TAG}^{commit}")" != "$(git rev-parse HEAD)" ]; then
        echo "!! tag ${TAG} 已存在且指向其他 commit"
        exit 1
    fi
else
    git tag "$TAG"
    TAG_CREATED=1
fi

echo "==> 构建 ${TAG}（本地 tag 用于版本注入）"
./build.sh
APP="$DIR/$APP_NAME"
BINARY="$APP/Contents/MacOS/$EXECUTABLE"
if [ "$(/usr/libexec/PlistBuddy -c 'Print :CUBuildVersion' "$APP/Contents/Info.plist")" != "$TAG" ]; then
    echo "!! 构建版本与 ${TAG} 不一致"
    exit 1
fi

echo "==> 离线回归与签名校验"
"$BINARY" --self-test
codesign --verify --deep --strict "$APP"

echo "==> 打包并校验发布资产（DMG 人工安装，zip 自动更新）"
STAGING="$(mktemp -d)"
cp -R "$APP" "$STAGING/"
ln -s /Applications "$STAGING/Applications"
hdiutil create -volname "$EXECUTABLE $TAG" -srcfolder "$STAGING" -ov -format UDZO "$TMP/$EXECUTABLE.dmg" >/dev/null
ditto -c -k --sequesterRsrc --keepParent "$APP" "$TMP/$EXECUTABLE.zip"
# update.sh 按相同相对文件名重新计算并逐字节比对单行清单。
(cd "$TMP" && shasum -a 256 "$EXECUTABLE.zip" > "$EXECUTABLE.zip.sha256")
hdiutil verify "$TMP/$EXECUTABLE.dmg" >/dev/null
unzip -t "$TMP/$EXECUTABLE.zip" >/dev/null

# 上传前再读一次，使用最新状态。绝不删除现有附件。
read_plan "$TMP"
if [ "$INITIAL_STATE" = draft ] && [ "$STATE" = absent ]; then
    echo "!! 草稿在构建期间被删除，停止发布" >&2
    exit 1
fi
echo "==> 推送 tag 并创建/补全 GitHub Release"
git push origin "$TAG"
TAG_PUSHED=1
if [ "$STATE" = draft ]; then
    ASSETS=()
    while IFS= read -r name; do ASSETS+=("$TMP/$name"); done < <(tail -n +2 "$TMP/plan")
    gh release upload "$TAG" --repo "$REPO" "${ASSETS[@]}"
    echo "==> 已补齐草稿缺失附件，未发布；请人工核对"
else
    gh release create "$TAG" --repo "$REPO" --verify-tag --title "$TAG" --notes-file "$NOTES" \
        "$TMP/$EXECUTABLE.dmg" "$TMP/$EXECUTABLE.zip" "$TMP/$EXECUTABLE.zip.sha256"
    echo "✅ 已发布 ${TAG}"
fi

#!/bin/bash
# 编译并打包 CodexUsage 菜单栏小工具
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
APP="$DIR/CodexUsage.app"
# 两个架构、普通版和暖光预览都检查完整并发隔离。CI 额外阻止新增编译警告。
SWIFT_FLAGS=(-O -strict-concurrency=complete -warn-concurrency)
if [[ "${CODEX_USAGE_WARNINGS_AS_ERRORS:-0}" == "1" ]]; then
    SWIFT_FLAGS+=(-warnings-as-errors)
fi
if [[ "${1:-}" == "--ember-preview" ]]; then
    APP="$DIR/CodexUsage-Ember.app"
    SWIFT_FLAGS+=(-D EMBER_PREVIEW)
fi

# 版本注入：tag 即版本（git describe），无 tag 退化短 hash，未提交改动追加 -dirty。
# 打包时写进产物 Info.plist 自定义键（CUBuildVersion），app 运行时读 Bundle——不能生成第二个 .swift：
# 多文件编译下只有 main.swift 允许 top-level 代码，CodexUsage.swift 的命令行入口依赖 top-level
VERSION_DESCRIBE="$(git -C "$DIR" describe --tags --always --dirty 2>/dev/null || echo unknown)"
COMMIT="$(git -C "$DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)"

echo "== 版本 ${VERSION_DESCRIBE}（commit ${COMMIT}）=="

# 图标：缺失时用脚本生成（macOS 13+ 自带 swift / iconutil）
if [ ! -f "$DIR/AppIcon.icns" ]; then
    echo "== 生成图标 =="
    (cd "$DIR" && swift scripts/icon_gen.swift)
fi

# 原生液态玻璃需要使用 macOS 26 或更新 SDK 构建。
SDK_VERSION="$(xcrun --show-sdk-version 2>/dev/null || true)"
SDK_MAJOR="${SDK_VERSION%%.*}"
if ! [[ "$SDK_MAJOR" =~ ^[0-9]+$ ]] || [ "$SDK_MAJOR" -lt 26 ]; then
    echo "错误: 需要 macOS 26+ SDK 编译" >&2
    exit 1
fi

echo "== 编译内置 zstd 解码（vendor/zstddeclib.c，上游 v1.5.7，BSD-3-Clause）=="
# 单文件解码源进程内解压 .zst 归档：系统 Compression 框架不含 zstd，外部 zstd 命令
# 会把环境负担转嫁给用户（缺失时 30 天口径缺失并提示 brew install）；内置后任何
# 用户环境都完整计入压缩会话
BUILD_TEMP="$(mktemp -d "${TMPDIR:-/tmp}/codexusage-build.XXXXXXXX")"
trap 'rm -rf "$BUILD_TEMP"' EXIT
# universal 双架构：arm64 + x86_64 各编译一遍后 lipo 合并，Intel Mac 原生运行。
# 源码无架构专属代码，双架构只增加编译遍数；update.sh 下载单一 zip，链路零改动
for ARCH in arm64 x86_64; do
    # cc 目标与 swiftc 保持一致（macos13.0），否则链接时版本不匹配告警
    /usr/bin/cc -O2 -target ${ARCH}-apple-macos13.0 -I "$DIR/vendor" -c "$DIR/vendor/zstd_bridge.c" -o "$BUILD_TEMP/zstd_${ARCH}.o"
done

echo "== 编译 Swift 源码（universal: arm64 + x86_64）=="
# 必须显式指定部署目标：本机 CLT 默认 target 是 macosx28.0（比当前系统 macOS 27 新），
# 缺省编译出的二进制 minos=28.0 会被 LaunchServices 拒绝（"不能与此版本 macOS 配合使用"）。
cp "$DIR/CodexUsage.swift" "$BUILD_TEMP/main.swift"
# Sources 只放随应用编译的模块。离线自检仍随包提供，唯一顶层入口为 main.swift。
SOURCES=("$DIR"/Sources/*.swift)
for ARCH in arm64 x86_64; do
    swiftc "${SWIFT_FLAGS[@]}" -target ${ARCH}-apple-macos13.0 -import-objc-header "$DIR/vendor/zstd_bridge.h" \
        -o "$BUILD_TEMP/CodexUsage-${ARCH}" "$BUILD_TEMP/main.swift" "${SOURCES[@]}" "$BUILD_TEMP/zstd_${ARCH}.o"
done
lipo -create -output "$BUILD_TEMP/CodexUsage-bin" \
    "$BUILD_TEMP/CodexUsage-arm64" "$BUILD_TEMP/CodexUsage-x86_64"

echo "== 打包 .app =="
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
mkdir -p "$APP/Contents/Resources"
cp "$DIR/Info.plist" "$APP/Contents/Info.plist"
cp "$DIR/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cp "$DIR/Resources/QuotaMark.png" "$APP/Contents/Resources/QuotaMark.png"
mv "$BUILD_TEMP/CodexUsage-bin" "$APP/Contents/MacOS/CodexUsage"
chmod +x "$APP/Contents/MacOS/CodexUsage"

# 产物版本号取 describe 的数字前缀（v1.0.0 / v1.0.0-3-gx → 1.0.0）；无 tag 时 0.0.0
PLIST_VERSION="0.0.0"
case "$VERSION_DESCRIBE" in
    v[0-9]*)
        PLIST_VERSION="${VERSION_DESCRIBE#v}"
        PLIST_VERSION="${PLIST_VERSION%%-*}"
        ;;
esac
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $PLIST_VERSION" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $PLIST_VERSION" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CUBuildVersion string ${VERSION_DESCRIBE}" "$APP/Contents/Info.plist"

# 就地更新脚本随包内置：app 菜单点击更新时由后台作业运行（从 GitHub Releases 下载
# 发布包替换，不依赖 clone 目录），见 Sources/AppDelegate.swift 中的 onUpdateApp
if [[ "${1:-}" == "--ember-preview" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier com.local.codex-usage.ember-preview" \
        -c "Set :CFBundleName CodexUsage-Ember" -c "Set :CFBundleDisplayName CodexUsage 暖光预览" "$APP/Contents/Info.plist"
else
    cp "$DIR/scripts/update.sh" "$APP/Contents/Resources/update.sh"
    chmod +x "$APP/Contents/Resources/update.sh"
fi

# zstd 解码已编译进主二进制（见上方 cc 步骤），无额外运行时依赖

echo "== ad-hoc 签名 =="
codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict "$APP"

echo "== 完成: ${APP}（版本 ${VERSION_DESCRIBE}）=="

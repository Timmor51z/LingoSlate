#!/bin/zsh
# 安装编译好的 LingoSlate（Apple 芯片或 Intel Mac，macOS 15 或更新）
# 用法：curl -fsSL https://github.com/Timmor51z/LingoSlate/releases/download/<版本>/install.sh | zsh

set -euo pipefail

TAG="@TAG@"
BASE_URL="https://github.com/Timmor51z/LingoSlate/releases/download/$TAG"
APP_DEST="$HOME/Applications/LingoSlate.app"
APP_BACKUP="$HOME/Applications/LingoSlate-previous.app"

fail() { print -u2 -P "%F{red}✗ $1%f"; exit 1; }

[[ "$(uname -s)" == "Darwin" ]] || fail "只能在 Mac 上安装"
# uname 在 Rosetta 终端里会报 x86_64，所以直接问硬件
if [[ "$(sysctl -n hw.optional.arm64 2>/dev/null)" == "1" ]]; then
    CHIP="Apple 芯片"
    PACKAGE="LingoSlate-macOS-AppleSilicon.zip"
    SHA256="@SHA256_APPLE_SILICON@"
else
    CHIP="Intel"
    PACKAGE="LingoSlate-macOS-Intel.zip"
    SHA256="@SHA256_INTEL@"
fi
MACOS_VERSION="$(sw_vers -productVersion)"
(( ${MACOS_VERSION%%.*} >= 15 )) || fail "需要 macOS 15 或更新，当前是 $MACOS_VERSION"
if pgrep -x LingoSlate >/dev/null; then
    fail "LingoSlate 正在运行。请下课并退出它，然后重新运行这条命令"
fi

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT
print "正在下载 LingoSlate $TAG（$CHIP）"
curl -fL --progress-bar "$BASE_URL/$PACKAGE" -o "$WORK_DIR/LingoSlate.zip"
[[ "$(shasum -a 256 "$WORK_DIR/LingoSlate.zip" | awk '{print $1}')" == "$SHA256" ]] \
    || fail "下载的文件校验不一致，没有安装"
ditto -x -k "$WORK_DIR/LingoSlate.zip" "$WORK_DIR"
codesign --verify --deep --strict "$WORK_DIR/LingoSlate.app" || fail "应用不完整，没有安装"

mkdir -p "${APP_DEST:h}"
if [[ -d "$APP_DEST" ]]; then
    rm -rf "$APP_BACKUP"
    mv "$APP_DEST" "$APP_BACKUP"
    print "旧版保留在 $APP_BACKUP"
fi
ditto "$WORK_DIR/LingoSlate.app" "$APP_DEST"
open "$APP_DEST"
print "安装完成：$APP_DEST"
print "macOS 可能会再次询问麦克风、系统录音和钥匙串权限，允许即可。"

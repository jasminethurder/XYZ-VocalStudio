#!/bin/bash
# 构建 "XYZ VocalStudio.app" 到 ./build（release，ad-hoc 签名）。
#   scripts/build-app.sh            release，本机架构
#   scripts/build-app.sh debug      debug
#   scripts/build-app.sh install    release 并安装到 /Applications（旧版移到废纸篓）
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MODE="${1:-release}"
CONFIG="release"; [ "$MODE" = "debug" ] && CONFIG="debug"
APP="$ROOT/build/XYZ VocalStudio.app"
SCRATCH="$ROOT/.build"

cd "$ROOT"
echo "==> swift build ($CONFIG)"
swift build -c "$CONFIG" --scratch-path "$SCRATCH" --product VocalStudio
swift build -c "$CONFIG" --scratch-path "$SCRATCH" --product vocalcli
BIN="$(swift build -c "$CONFIG" --scratch-path "$SCRATCH" --show-bin-path)"

echo "==> assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/VocalStudio" "$APP/Contents/MacOS/VocalStudio"
cp "$BIN/vocalcli" "$APP/Contents/MacOS/vocalcli"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"
# SwiftPM 生成的资源包（如果有）
for b in "$BIN"/*.bundle; do [ -e "$b" ] && cp -R "$b" "$APP/Contents/Resources/"; done

if [ ! -f "$ROOT/Resources/AppIcon.icns" ]; then
    echo "==> rendering icon"
    ICON_PNG="$ROOT/build/icon_1024.png"
    swift "$ROOT/scripts/make-icon.swift" "$ICON_PNG"
    ICONSET="$ROOT/build/AppIcon.iconset"
    rm -rf "$ICONSET" && mkdir -p "$ICONSET"
    for s in 16 32 128 256 512; do
        sips -z $s $s "$ICON_PNG" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
        d=$((s * 2))
        sips -z $d $d "$ICON_PNG" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
    done
    iconutil -c icns "$ICONSET" -o "$ROOT/Resources/AppIcon.icns"
    rm -rf "$ICONSET"
fi
cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"

echo "==> ad-hoc signing"
codesign --force --sign - "$APP/Contents/MacOS/vocalcli"
codesign --force --sign - "$APP"

if [ "$MODE" = "install" ]; then
    DEST="/Applications/XYZ VocalStudio.app"
    if [ -d "$DEST" ]; then
        osascript -e 'tell application "XYZ VocalStudio" to quit' >/dev/null 2>&1 || true
        sleep 1
        TRASH="$HOME/.Trash/XYZ VocalStudio $(date +%Y%m%d-%H%M%S).app"
        mv "$DEST" "$TRASH"
        echo "==> 旧版已移到废纸篓：$TRASH"
    fi
    cp -R "$APP" "$DEST"
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$DEST" >/dev/null 2>&1 || true
    echo "==> 已安装到 $DEST"
fi

echo "==> done: $APP"

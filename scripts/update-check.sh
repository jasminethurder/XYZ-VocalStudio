#!/bin/bash
# 一键更新的实机检查：在临时目录里开一个 XYZ VocalStudio，让它从本机的假发布页真的更新自己一次。
#   - 用单独的 Bundle ID（偏好设置、最近的工程都是空的），不碰平常在用的 XYZ VocalStudio 和它的工程；
#   - 更新包用一把临时生成的测试密钥签名，“新版本”是一个只会写一行记录的空壳应用；
#   - 不联网：发布页是 127.0.0.1 上的一个临时 HTTP 服务。
#
#   scripts/update-check.sh <一个空的临时目录>
#
# 检查两件事：签名正确的新版本会被下载、替换并重新打开；被改动过的更新包会被拒绝，原来的应用保持不动。
# 运行时屏幕上会短暂出现一个 XYZ VocalStudio 窗口（欢迎页）。
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${1:?用法：update-check.sh <一个空的临时目录>}"
if [ -e "$WORK" ] && [ -n "$(ls -A "$WORK" 2>/dev/null)" ]; then echo "✘ $WORK 不是空的，换一个目录"; exit 1; fi
mkdir -p "$WORK"
WORK="$(cd "$WORK" && pwd -P)"
OUT="$WORK/out"; FEED="$WORK/feed"; APPS="$WORK/Applications"
mkdir -p "$OUT" "$FEED" "$APPS"
TEST_ID="app.xyz.vocalstudio.updatecheck"
APP_NAME="XYZ VocalStudio.app"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

SERVER=""; APP_PID=""
cleanup() {
  [ -n "$APP_PID" ] && kill "$APP_PID" 2>/dev/null
  [ -n "$SERVER" ] && kill "$SERVER" 2>/dev/null
  pkill -f "$APPS/$APP_NAME/Contents/MacOS/" 2>/dev/null
  sleep 1  # 等测试应用退出、写完偏好设置再删
  defaults delete "$TEST_ID" >/dev/null 2>&1
  rm -f "$HOME/Library/Preferences/$TEST_ID.plist"
  rm -rf "$HOME/Library/Saved Application State/$TEST_ID.savedState"
  for a in "$APPS"/*.app "$WORK"/new/*.app; do [ -e "$a" ] && "$LSREGISTER" -u "$a" >/dev/null 2>&1; done
}
trap cleanup EXIT
fail() { echo "✘ $*"; exit 1; }
tool() { "$ROOT/.build/release/VocalStudioRelease" "$@"; }

cd "$ROOT"
echo "▸ 构建"
./scripts/build-app.sh >"$OUT/build.log" 2>&1 || fail "构建失败，见 $OUT/build.log"
swift build -c release --product VocalStudioRelease >>"$OUT/build.log" 2>&1 || fail "构建 VocalStudioRelease 失败"

echo "▸ 准备测试密钥、旧版本和“新版本”"
PRIV="$(tool keygen)"
PUB="$(printf '%s' "$PRIV" | tool public-key)"

make_old() {
  rm -rf "$APPS/$APP_NAME"
  ditto "build/$APP_NAME" "$APPS/$APP_NAME"
  local plist="$APPS/$APP_NAME/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $TEST_ID" -c "Set :CFBundleShortVersionString 1.0" "$plist"
  /usr/libexec/PlistBuddy -c "Set :VSUpdatePublicKey $PUB" "$plist" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Add :VSUpdatePublicKey string $PUB" "$plist"
  codesign --force --sign - "$APPS/$APP_NAME" >/dev/null 2>&1 || fail "给旧版本签名失败"
}

# “新版本”：同一个 Bundle ID、版本 99.0，打开后只在 out/relaunched.txt 里写一行
NEW="$WORK/new/$APP_NAME"
mkdir -p "$NEW/Contents/MacOS"
cat > "$WORK/new/stub.c" <<EOF
#include <stdio.h>
#include <stdlib.h>
int main(void) { FILE *f = fopen("$OUT/relaunched.txt", "a"); if (!f) return 1; fputs(getenv("VOCALSTUDIO_UPDATE_FEED") ? "new version opened with VOCALSTUDIO_UPDATE_FEED\n" : "new version opened\n", f); fclose(f); return 0; }
EOF
clang -O2 -o "$NEW/Contents/MacOS/VocalStudio" "$WORK/new/stub.c" || fail "编译空壳应用失败"
cat > "$NEW/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$TEST_ID</string>
  <key>CFBundleShortVersionString</key><string>99.0</string>
  <key>CFBundleExecutable</key><string>VocalStudio</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSUIElement</key><true/>
</dict></plist>
EOF
codesign --force --sign - "$NEW" >/dev/null 2>&1 || fail "给空壳应用签名失败"

PORT="$(python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
publish() {  # $1 = good | tampered
  rm -f "$FEED"/*
  ditto -c -k --keepParent "$NEW" "$FEED/XYZ-VocalStudio.zip"
  local sig; sig="$(printf '%s' "$PRIV" | tool sign "$FEED/XYZ-VocalStudio.zip")"
  echo "测试用的更新" | tool manifest --version 99.0 --build 99 --min-os 14.0 \
    --url "http://127.0.0.1:$PORT/XYZ-VocalStudio.zip" --signature "$sig" "$FEED/XYZ-VocalStudio.zip" > "$FEED/update.json"
  # 签名之后再改动更新包：大小不变，只改最后一个字节
  if [ "$1" = tampered ]; then
    python3 -I -c 'import sys; p = sys.argv[1]; d = bytearray(open(p, "rb").read()); d[-1] ^= 1; open(p, "wb").write(d)' "$FEED/XYZ-VocalStudio.zip"
  fi
}
python3 -I -m http.server "$PORT" --bind 127.0.0.1 --directory "$FEED" >"$OUT/server.log" 2>&1 &
SERVER=$!
disown "$SERVER"
sleep 1

launch_old() {
  defaults delete "$TEST_ID" >/dev/null 2>&1
  VOCALSTUDIO_UPDATE_FEED="http://127.0.0.1:$PORT/update.json" VOCALSTUDIO_UPDATE_AUTOINSTALL=1 \
    "$APPS/$APP_NAME/Contents/MacOS/VocalStudio" >>"$OUT/app.log" 2>&1 &
  APP_PID=$!
  disown "$APP_PID"
}
installed_version() { /usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APPS/$APP_NAME/Contents/Info.plist" 2>/dev/null; }

echo "▸ 第一轮：签名正确的新版本"
make_old; publish good; rm -f "$OUT/relaunched.txt"; launch_old
for _ in $(seq 1 120); do [ -s "$OUT/relaunched.txt" ] && break; sleep 0.5; done
[ -s "$OUT/relaunched.txt" ] || fail "60 秒内没有换成新版本并重新打开（见 $OUT/app.log、$OUT/server.log）"
kill -0 "$APP_PID" 2>/dev/null && fail "旧版本没有退出"
APP_PID=""
[ "$(installed_version)" = "99.0" ] || fail "装好的版本是 $(installed_version)，不是 99.0"
grep -q "VOCALSTUDIO_UPDATE_FEED" "$OUT/relaunched.txt" && fail "新版本打开时还带着调试用的更新地址"
grep -q "GET /update.json" "$OUT/server.log" && grep -q "GET /XYZ-VocalStudio.zip" "$OUT/server.log" || fail "没有从假发布页下载"
echo "  ✓ 下载、验签、替换、退出并打开新版本"

echo "▸ 第二轮：被改动过的更新包"
make_old; publish tampered; rm -f "$OUT/relaunched.txt"; : > "$OUT/server.log.2"
launch_old
for _ in $(seq 1 40); do [ "$(grep -c 'GET /XYZ-VocalStudio.zip' "$OUT/server.log")" -ge 2 ] && break; sleep 0.5; done
sleep 3
[ "$(grep -c 'GET /XYZ-VocalStudio.zip' "$OUT/server.log")" -ge 2 ] || fail "第二轮没有去下载更新包"
kill -0 "$APP_PID" 2>/dev/null || fail "旧版本退出了（不应该安装被改动过的更新包）"
[ "$(installed_version)" = "1.0" ] || fail "被改动过的更新包被装上了（版本 $(installed_version)）"
[ -e "$OUT/relaunched.txt" ] && fail "被改动过的更新包被打开了"
echo "  ✓ 签名不对，没有安装，原来的应用还在运行"

echo "✓ 一键更新检查通过（记录在 $OUT）"

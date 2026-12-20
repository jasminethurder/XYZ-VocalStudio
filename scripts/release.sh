#!/bin/bash
# 发布新版本到 GitHub Releases：装了 XYZ VocalStudio 的人点“检查更新”就能一键升级。
#
#   ./scripts/release.sh --setup-key      第一次发布前运行一次：生成签名密钥（存进“钥匙串”），公钥写进 Info.plist
#   ./scripts/release.sh 1.2              发布 1.2，更新说明按提交记录自动生成
#   ./scripts/release.sh 1.2 "修复了…"     发布 1.2，自己写更新说明（支持 Markdown）
#
# 依次做的事：检查 → 跑测试 → 改版本号并提交 → 推送 → 打包 XYZ-VocalStudio.zip（Apple 芯片）→ 用钥匙串里的私钥签名
#            → 在 GitHub 上创建 Release（XYZ-VocalStudio.zip 和 update.json）
set -euo pipefail
cd "$(dirname "$0")/.."

PLIST=Resources/Info.plist
KEY_SERVICE="VocalStudio Update Signing"
KEY_ACCOUNT="ed25519"
APP="build/XYZ VocalStudio.app"
ZIP="dist/XYZ-VocalStudio.zip"

plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$PLIST" 2>/dev/null || true; }
tool() { swift run -q VocalStudioRelease "$@"; }
private_key() { security find-generic-password -s "$KEY_SERVICE" -a "$KEY_ACCOUNT" -w 2>/dev/null; }
die() { echo "✗ $*" >&2; exit 1; }
# 用 gh 的登录凭据访问 GitHub，不需要改全局 git 设置。
# 先清空其他凭据助手，免得 git 把令牌另存进钥匙串
gitgh() { git -c credential.helper= -c 'credential.helper=!gh auth git-credential' "$@"; }

# ---------- 第一次：生成签名密钥 ----------
if [ "${1:-}" = "--setup-key" ]; then
    if private_key >/dev/null; then
        PUB="$(private_key | tool public-key)"
        if [ "$PUB" = "$(plist VSUpdatePublicKey)" ]; then
            echo "✓ 钥匙串里已经有签名密钥，和 Info.plist 里的公钥一致，不需要再生成。"
            exit 0
        fi
        die "钥匙串里已经有一把签名密钥，但和 Info.plist 里的公钥不一致。为了不让已安装的 XYZ VocalStudio 收不到更新，这里不会覆盖它。"
    fi
    KEY="$(tool keygen)"
    # 通过标准输入交给 security，私钥不会出现在命令行参数里
    printf 'add-generic-password -s "%s" -a "%s" -l "%s" -w "%s"\n' \
        "$KEY_SERVICE" "$KEY_ACCOUNT" "VocalStudio Update Signing Key" "$KEY" | security -i >/dev/null
    private_key >/dev/null || die "存进钥匙串失败"
    PUB="$(printf '%s' "$KEY" | tool public-key)"
    /usr/libexec/PlistBuddy -c "Set :VSUpdatePublicKey $PUB" "$PLIST" 2>/dev/null \
        || /usr/libexec/PlistBuddy -c "Add :VSUpdatePublicKey string $PUB" "$PLIST"
    echo "✓ 已生成签名密钥，存在“钥匙串访问”里（搜索 VocalStudio），公钥已写进 $PLIST。"
    echo "  请备份这把密钥：丢了以后，已经装好的 XYZ VocalStudio 就不再接受你发布的更新。"
    exit 0
fi

# ---------- 发布 ----------
VERSION="${1:-}"
NOTES="${2:-}"
[[ "$VERSION" =~ ^[0-9]+(\.[0-9]+){0,3}$ ]] || die "用法：./scripts/release.sh 版本号 [更新说明]，例如 ./scripts/release.sh 1.2"
TAG="v$VERSION"

REPO="$(plist VSUpdateRepository)"
[ -n "$REPO" ] || die "Info.plist 里没有 VSUpdateRepository"
PUB="$(plist VSUpdatePublicKey)"
[ -n "$PUB" ] || die "Info.plist 里没有公钥，先运行 ./scripts/release.sh --setup-key"
private_key >/dev/null || die "钥匙串里没有签名密钥，先运行 ./scripts/release.sh --setup-key"
[ "$(private_key | tool public-key)" = "$PUB" ] || die "钥匙串里的签名密钥和 Info.plist 里的公钥不一致"
gh auth status >/dev/null 2>&1 || die "GitHub 命令行没有登录，先运行 gh auth login"
[ "$(git rev-parse --abbrev-ref HEAD)" = "main" ] || die "请在 main 分支上发布"
git diff --quiet && git diff --cached --quiet || die "还有没提交的改动，请先提交"
gitgh fetch -q origin main || die "连不上 GitHub 仓库"
git merge-base --is-ancestor origin/main HEAD || die "GitHub 上的 main 有本地没有的提交，先运行 git pull"
gitgh push -q --dry-run origin main || die "没有权限推送到 GitHub，先运行 gh auth login"
gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1 && die "$TAG 已经发布过了"

CURRENT="$(plist CFBundleShortVersionString)"
if [ "$CURRENT" != "$VERSION" ] && [ "$(printf '%s\n%s\n' "$CURRENT" "$VERSION" | sort -V | tail -1)" != "$VERSION" ]; then
    die "新版本号 $VERSION 不比现在的 $CURRENT 大"
fi

mkdir -p dist
echo "▸ 运行测试"
if ! swift test > dist/test.log 2>&1; then
    tail -30 dist/test.log
    die "测试没有通过，先修好再发布"
fi

if [ "$CURRENT" != "$VERSION" ]; then
    BUILD=$(( $(plist CFBundleVersion) + 1 ))
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" -c "Set :CFBundleVersion $BUILD" "$PLIST"
    git add "$PLIST"
    # RELEASE_COMMIT_TRAILER：需要时给提交说明加一行署名
    git commit -q -m "Release $VERSION${RELEASE_COMMIT_TRAILER:+

$RELEASE_COMMIT_TRAILER}"
    echo "▸ 版本号改成 $VERSION（构建号 $BUILD），已提交"
fi
BUILD="$(plist CFBundleVersion)"

echo "▸ 推送到 GitHub"
gitgh push -q origin main

echo "▸ 打包"
./scripts/build-app.sh > dist/build.log 2>&1 || { tail -30 dist/build.log; die "构建失败"; }
# 只支持 Apple 芯片（见 README），所以发布 arm64 版本
[ "$(lipo -archs "$APP/Contents/MacOS/VocalStudio")" = "arm64" ] || die "打包出来的不是 Apple 芯片（arm64）版本"
rm -f "$ZIP" dist/update.json
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
BUILT="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
[ "$BUILT" = "$VERSION" ] || die "打包出来的版本号是 $BUILT，不是 $VERSION"

echo "▸ 签名"
SIG="$(private_key | tool sign "$ZIP")"
tool verify "$ZIP" "$SIG" "$PUB" >/dev/null || die "签名验证失败"

echo "▸ 在 GitHub 上发布 $TAG"
DRAFT=0
trap 'if [ $DRAFT = 1 ]; then gh release delete "$TAG" --repo "$REPO" --yes >/dev/null 2>&1; echo "已删除没发布完的草稿 $TAG" >&2; fi' EXIT
NOTE_ARGS=(--generate-notes)
[ -n "$NOTES" ] && NOTE_ARGS=(--notes "$NOTES")
gh release create "$TAG" "$ZIP" --repo "$REPO" --target "$(git rev-parse HEAD)" \
    --title "XYZ VocalStudio $VERSION" "${NOTE_ARGS[@]}" --draft >/dev/null
DRAFT=1
gh release view "$TAG" --repo "$REPO" --json body --jq .body \
    | tool manifest --version "$VERSION" --build "$BUILD" --min-os "$(plist LSMinimumSystemVersion)" \
        --url "https://github.com/$REPO/releases/download/$TAG/$(basename "$ZIP")" --signature "$SIG" "$ZIP" \
    > dist/update.json
gh release upload "$TAG" dist/update.json --repo "$REPO" >/dev/null
gh release edit "$TAG" --repo "$REPO" --draft=false --latest >/dev/null
DRAFT=0

echo "✓ 已发布 XYZ VocalStudio $VERSION：https://github.com/$REPO/releases/tag/$TAG"
echo "  最新版的下载链接（可以直接发给别人）：https://github.com/$REPO/releases/latest/download/$(basename "$ZIP")"

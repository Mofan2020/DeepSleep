#!/bin/sh
#
#  build-release.sh
#  Deep Sleep
#
#  构建 Release 并打包成 GitHub Release 需要的两个文件：
#
#      DeepSleep.zip            —— 应用本体（文件名固定，自动更新会去找它）
#      DeepSleep.zip.sha256     —— 摘要文件（可选，但有的话自动更新会校验）
#
#  用法：scripts/build-release.sh
#  产物：build/release/ 下
#
#  版本号：
#    · 默认用 project.yml 的 MARKETING_VERSION（正式版 / 预发布版，vX.Y.Z）；
#    · 设置环境变量 DEEPSLEEP_NIGHTLY_VERSION=NYYYYMMDD_X（GitHub Actions 的
#      main 分支构建会自动算好）时，改用这个 nightly 版本号，并把基准版本写进
#      Info.plist 的 DSNightlyBaseVersion，供应用切回正式版渠道时比较。
#
#  注意 zip 内必须是「Deep Sleep.app」这一层，而不是它的内容 ——
#  ditto 的 --keepParent 正是为此。少了它，自动更新解出来的会是一堆
#  散文件而不是一个可替换的 .app。
#

set -eu

cd "$(dirname "$0")/.."

BASE_VERSION=$(/usr/bin/sed -n 's/^ *MARKETING_VERSION: *"\(.*\)"/\1/p' project.yml | head -1)
if [ -z "$BASE_VERSION" ]; then
    echo "无法从 project.yml 读出 MARKETING_VERSION" >&2
    exit 1
fi

NIGHTLY_VERSION="${DEEPSLEEP_NIGHTLY_VERSION:-}"
if [ -n "$NIGHTLY_VERSION" ]; then
    case "$NIGHTLY_VERSION" in
        N*) ;;
        *)
            echo "DEEPSLEEP_NIGHTLY_VERSION 形状不对：${NIGHTLY_VERSION}（应为 NYYYYMMDD_X）" >&2
            exit 1
            ;;
    esac
    if ! printf '%s' "$NIGHTLY_VERSION" | /usr/bin/grep -Eq '^N[0-9]{8}_[0-9]+$'; then
        echo "DEEPSLEEP_NIGHTLY_VERSION 形状不对：${NIGHTLY_VERSION}（应为 NYYYYMMDD_X）" >&2
        exit 1
    fi
    VERSION="$NIGHTLY_VERSION"
else
    VERSION="$BASE_VERSION"
fi

OUT="build/release"
APP="build/Build/Products/Release/Deep Sleep.app"

echo "==> 版本 $VERSION"
if [ -n "$NIGHTLY_VERSION" ]; then
    echo "==> nightly 构建：基准版本 $BASE_VERSION"
fi
echo "==> 生成工程"
/usr/local/bin/xcodegen generate >/dev/null 2>&1 || xcodegen generate >/dev/null

echo "==> 构建 Release"
xcodebuild -project DeepSleep.xcodeproj \
           -scheme DeepSleep \
           -configuration Release \
           -derivedDataPath build \
           MARKETING_VERSION="$VERSION" \
           build -quiet

if [ ! -d "$APP" ]; then
    echo "构建产物不存在：$APP" >&2
    exit 1
fi

# 产物里的版本号必须与预期的一致，否则自动更新会认为下载的包
# 与声称的版本不符而拒绝安装 —— 与其等到用户那边才发现，不如这里就拦下。
BUILT_VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")
if [ "$BUILT_VERSION" != "$VERSION" ]; then
    echo "版本不一致：预期 ${VERSION}，产物是 ${BUILT_VERSION}" >&2
    exit 1
fi

if [ -n "$NIGHTLY_VERSION" ]; then
    # 基准版本用来在「切回正式版渠道」时比较：nightly 版本号不能与 X.Y.Z 直接比。
    echo "==> 写入 nightly 基准版本 $BASE_VERSION"
    /usr/libexec/PlistBuddy -c "Delete :DSNightlyBaseVersion" "$APP/Contents/Info.plist" 2>/dev/null || true
    /usr/libexec/PlistBuddy -c "Add :DSNightlyBaseVersion string $BASE_VERSION" "$APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Delete :DSNightlyRunNumber" "$APP/Contents/Info.plist" 2>/dev/null || true
fi

echo "==> 用固定身份签名"
#
# 为什么必须换掉 ad-hoc：
#
# ad-hoc 签名没有身份，macOS 用它算出来的 designated requirement 是 cdhash，
# 也就是「这个 App 是哪个 App」每次构建答案都不同。钥匙串里「本程序始终允许」
# 这类授权按**签名身份**匹配，于是每次升级，AI 保活存的 API Key 都要求重新授权。
#
# 换成固定证书（DeepSleep 证书中心签发的 CN=Skyc8266 代码签名证书）之后，
# requirement 变成 `identifier "com.skyc8266.deepsleep" and certificate ...`
# —— 重建、换版本号都不变，授权得以延续。
#
# 这一步不能挪回 Xcode 的构建设置：Xcode 的证书校验只接受 Apple 签发或自签根
# 的身份，中间 CA 签发的叶子证书会被判成 invalid（同一张证书 codesign 能签）。
#
# 找不到可用身份时脚本会失败退出，**不会静默退回 ad-hoc** —— 静默退回的话，
# 产物看起来正常，等问题冒出来已经是用户升完级、又要重新授权的时候。
./scripts/sign-app.sh "$APP"

echo "==> 打包"
/bin/rm -rf "$OUT"
/bin/mkdir -p "$OUT"
/usr/bin/ditto -c -k --keepParent "$APP" "$OUT/DeepSleep.zip"

echo "==> 计算摘要"
cd "$OUT"
/usr/bin/shasum -a 256 DeepSleep.zip | /usr/bin/awk '{print $1}' > DeepSleep.zip.sha256

echo
echo "产物："
/bin/ls -lh DeepSleep.zip DeepSleep.zip.sha256
echo
if [ -n "$NIGHTLY_VERSION" ]; then
    echo "nightly 版本：v${VERSION}（不创建 Release）"
else
    echo "发 Release 用："
    echo "  gh release create v$VERSION '$OUT/DeepSleep.zip' '$OUT/DeepSleep.zip.sha256' \\"
    echo "     --title 'v$VERSION' --notes '...'"
fi

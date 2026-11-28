#!/bin/sh
#
#  sign-app.sh
#  Deep Sleep
#
#  用一个**固定的证书**给构建产物签名，替换 ad-hoc（`-`）。
#
#  为什么必须换掉 ad-hoc：
#
#    ad-hoc 签名没有身份，macOS 用它算出来的 designated requirement 是
#    cdhash ——「这个 App 是哪个 App」的答案每次构建都变。钥匙串里
#    「本程序始终允许」这类授权是按**签名身份**匹配的，于是每次升级，
#    AI 保活存的 API Key 授权都要重新点一遍。
#
#    换成固定证书后，requirement 里是这张证书的指纹，重建不变，授权延续。
#
#  为什么不在 Xcode 里设 CODE_SIGN_IDENTITY：
#
#    Xcode 的证书校验只接受 Apple 签发（或自签根）的身份。本项目用的是
#    ServBay 用户 CA 的中间证书签发的叶子证书，Xcode 直接报
#    「Signing certificate is invalid ... not valid for code signing」，
#    而同一张证书 `codesign --sign` 是能签的（实测签 /bin/ls 后
#    `codesign --verify --strict` 通过）。
#    所以构建仍由 Xcode 用 ad-hoc 完成，签这一层放在打包脚本里做。
#
#  用法：
#      scripts/sign-app.sh <path/to/App.app>
#      DEEPSLEEP_SIGN_IDENTITY=<证书 SHA-1 或名字> scripts/sign-app.sh ...
#
#  身份查找顺序：环境变量 → 钥匙串里 CN 为 Skyc8266 的那个**可用**身份。
#  找不到就失败退出，不会退回 ad-hoc —— 静默签成 ad-hoc 比不签更糟，
#  因为产物看起来正常，问题要等用户升级后重新授权才发现。
#
#  例外：CI 上没有签名证书（runner 的钥匙串里没有这张证书，私钥也不适合
#  放进仓库）。这时 workflow 显式设置 DEEPSLEEP_ALLOW_ADHOC=1，
#  脚本会**打印警告**并沿用构建时的 ad-hoc 签名。
#  「显式」是关键：没有这个环境变量时，找不到身份照样失败退出。
#  真要让 CI 也出固定签名版，得把证书私钥存进 GitHub Secrets。
#

set -eu

APP="${1:-}"
if [ -z "$APP" ] || [ ! -d "$APP" ]; then
    echo "用法：$0 <path/to/App.app>" >&2
    exit 2
fi

IDENTITY="${DEEPSLEEP_SIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ]; then
    # `find-identity -v -p codesigning` 只列**有效**身份（证书未过期、
    # 带私钥、EKU 允许代码签名）。同名证书可能有多个，这里按 CN 取第一个。
    IDENTITY=$(/usr/bin/security find-identity -v -p codesigning 2>/dev/null \
        | /usr/bin/sed -n 's/^ *[0-9]*) \([0-9A-F]\{40\}\) "Skyc8266".*$/\1/p' \
        | /usr/bin/head -1)
fi

if [ -z "$IDENTITY" ]; then
    if [ "${DEEPSLEEP_ALLOW_ADHOC:-0}" = "1" ]; then
        echo "==> 注意：没有找到固定签名身份，本次沿用构建时的 ad-hoc 签名。" >&2
        echo "==> 产物的 designated requirement 依赖 cdhash，升级后钥匙串里的授权需要重新授权。" >&2
        echo "==> 要让 CI 也出固定签名版，需要把证书私钥存进 GitHub Secrets。" >&2
        exit 0
    fi
    echo "找不到可用的签名身份 Skyc8266。" >&2
    echo "先确认证书已导入登录钥匙串，且带可用私钥：" >&2
    echo "    security find-identity -v -p codesigning" >&2
    exit 1
fi

echo "==> 签名身份：$IDENTITY"

# 嵌套的特权助手必须先签：外层 App 的封印会记录它的哈希，
# 先签外层再改内层，外层封印立刻失效。
HELPER="$APP/Contents/Library/PrivilegedHelperTools/deepsleep-helper"
if [ -f "$HELPER" ]; then
    echo "==> 签特权助手"
    /usr/bin/codesign --force --timestamp=none --sign "$IDENTITY" "$HELPER"
else
    echo "==> 没有内嵌助手，跳过"
fi

echo "==> 签应用本体"
/usr/bin/codesign --force --timestamp=none \
    --preserve-metadata=entitlements \
    --sign "$IDENTITY" "$APP"

# 校验三件事：签名有效（含嵌套）、身份是预期的那张证书、requirement 不再
# 依赖 cdhash。任何一条不满足都失败退出。
echo "==> 校验"
if ! /usr/bin/codesign --verify --strict --deep "$APP"; then
    echo "签名校验失败：$APP" >&2
    exit 1
fi

# 身份对不对：`codesign -dv` 对非 Apple 证书**不打印** Authority 行，
# 所以从签名里把叶子证书抽出来看 subject。
CERT_PREFIX=$(/usr/bin/mktemp -t dscert)
/usr/bin/codesign -d --extract-certificates="$CERT_PREFIX" "$APP" >/dev/null 2>&1 || true
SUBJECT=$(/usr/bin/openssl x509 -inform DER -in "${CERT_PREFIX}0" -noout -subject 2>/dev/null || true)
/usr/bin/rm -f "${CERT_PREFIX}"* 2>/dev/null || true
echo "    证书：${SUBJECT}"
case "$SUBJECT" in
    *CN=Skyc8266*) ;;
    *)
        echo "签出来的证书不是 Skyc8266：${SUBJECT}" >&2
        exit 1
        ;;
esac

REQUIREMENT=$(/usr/bin/codesign -d -r- "$APP" 2>/dev/null | /usr/bin/sed -n 's/.*designated => //p')
echo "    designated requirement：${REQUIREMENT}"
case "$REQUIREMENT" in
    *cdhash*)
        echo "requirement 仍然是 cdhash，等于没换成固定身份" >&2
        exit 1
        ;;
esac

echo "==> 完成"

#!/bin/sh
#
#  sign-app.sh
#  Deep Sleep
#
#  用一个固定的证书（CN=Skyc8266）给构建产物签名，替换 ad-hoc（`-`），
#  并同时签内嵌的特权助手。
#
#  为什么必须换掉 ad-hoc：
#    ad-hoc 签名没有身份，designated requirement 是 cdhash，每次构建都变；
#    钥匙串里「本程序始终允许」这类授权按签名身份匹配，于是每次升级都要
#    重新授权访问钥匙串。换成固定证书后 requirement 绑定证书指纹，重建不变。
#
#  为什么不在 Xcode 里设 CODE_SIGN_IDENTITY：
#    Xcode 只接受 Apple 签发（或自签根）的身份，本项目用的是本地 CA 签发的
#    叶子证书，Xcode 会报 Signing certificate is invalid；构建仍由 Xcode
#    用 ad-hoc 完成，签这一层放在打包脚本里做。
#
#  用法：
#      scripts/sign-app.sh <path/to/App.app>
#      scripts/sign-app.sh --verify <path/to/App.app>   # 只校验，不修改
#
#  签名身份：
#      DEEPSLEEP_SIGN_IDENTITY 显式指定（40 位 SHA-1 或名字），否则在钥匙串里
#      找 CN 为 Skyc8266 的可用身份。
#      DEEPSLEEP_SIGN_KEYCHAIN 指定临时钥匙串时，codesign 会带上 --keychain。
#
#  找不到可用身份直接失败退出，没有 ad-hoc 退回：用户下载到的版本必须带
#  固定签名，否则升级后会重新弹钥匙串授权。

set -eu

VERIFY_ONLY=0
if [ "${1:-}" = "--verify" ]; then
    VERIFY_ONLY=1
    APP="${2:-}"
else
    APP="${1:-}"
fi

if [ -z "$APP" ] || [ ! -d "$APP" ]; then
    echo "用法：$0 [--verify] <path/to/App.app>" >&2
    exit 2
fi

HELPER="$APP/Contents/Library/PrivilegedHelperTools/deepsleep-helper"

run_codesign_sign() {
    if [ -n "${DEEPSLEEP_SIGN_KEYCHAIN:-}" ]; then
        /usr/bin/codesign "$@" --keychain "$DEEPSLEEP_SIGN_KEYCHAIN"
    else
        /usr/bin/codesign "$@"
    fi
}

verify_binary_identity() {
    BINARY="$1"
    LABEL="$2"
    if [ ! -e "$BINARY" ]; then
        echo "缺少${LABEL}：$BINARY" >&2
        exit 1
    fi
    if ! /usr/bin/codesign --verify --strict --deep "$BINARY"; then
        echo "${LABEL}签名校验失败：$BINARY" >&2
        exit 1
    fi

    CERT_PREFIX=$(/usr/bin/mktemp -t dscert)
    /usr/bin/codesign -d --extract-certificates="$CERT_PREFIX" "$BINARY" >/dev/null 2>&1 || true
    SUBJECT=$(/usr/bin/openssl x509 -inform DER -in "${CERT_PREFIX}0" -noout -subject 2>/dev/null || true)
    /usr/bin/rm -f "${CERT_PREFIX}"* 2>/dev/null || true
    echo "    ${LABEL}证书：${SUBJECT}"
    case "$SUBJECT" in
        *CN=Skyc8266*) ;;
        *)
            echo "${LABEL}签名证书不是 Skyc8266：${SUBJECT}" >&2
            exit 1
            ;;
    esac

    REQUIREMENT=$(/usr/bin/codesign -d -r- "$BINARY" 2>/dev/null | /usr/bin/sed -n 's/.*designated => //p')
    echo "    ${LABEL} designated requirement：${REQUIREMENT}"
    case "$REQUIREMENT" in
        *cdhash*)
            echo "${LABEL}的 requirement 仍然是 cdhash，等于没有换成固定身份" >&2
            exit 1
            ;;
    esac
}

if [ "$VERIFY_ONLY" = "1" ]; then
    echo "==> 校验签名（只校验，不修改）"
    if [ ! -f "$HELPER" ]; then
        echo "缺少内嵌特权助手：$HELPER" >&2
        exit 1
    fi
    verify_binary_identity "$HELPER" "特权助手"
    verify_binary_identity "$APP" "应用本体"
    echo "==> 签名校验通过"
    exit 0
fi

IDENTITY="${DEEPSLEEP_SIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ]; then
    IDENTITY=$(/usr/bin/security find-identity -v -p codesigning 2>/dev/null \
        | /usr/bin/sed -n 's/^ *[0-9]*) \([0-9A-F]\{40\}\) "Skyc8266".*$/\1/p' \
        | /usr/bin/head -1)
fi

if [ -z "$IDENTITY" ]; then
    echo "找不到可用的签名身份 Skyc8266，拒绝产出未签名版本。" >&2
    echo "先确认代码签名证书已导入并受信任，且带可用私钥：" >&2
    echo "    security find-identity -v -p codesigning" >&2
    exit 1
fi

echo "==> 签名身份：$IDENTITY"

if [ ! -f "$HELPER" ]; then
    echo "缺少内嵌特权助手：$HELPER，无法签名" >&2
    exit 1
fi

# 嵌套的特权助手必须先签：外层 App 的封印会记录它的哈希，
# 先签外层再改内层，外层封印立刻失效。
echo "==> 签特权助手"
run_codesign_sign --force --timestamp=none --sign "$IDENTITY" "$HELPER"

echo "==> 签应用本体"
run_codesign_sign --force --timestamp=none \
    --preserve-metadata=entitlements \
    --sign "$IDENTITY" "$APP"

echo "==> 校验"
verify_binary_identity "$HELPER" "特权助手"
verify_binary_identity "$APP" "应用本体"

echo "==> 完成"

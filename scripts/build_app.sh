#!/usr/bin/env bash
# 构建并组装 dist/SayDo.app。
# 环境变量：
#   CONFIGURATION=release|debug        默认 release
#   SAYDO_VERSION=0.1.0               写入 CFBundleShortVersionString
#   SAYDO_BUILD=<n>                   写入 CFBundleVersion（默认取 git 提交数）
#   SAYDO_SIGN_IDENTITY=-             "-" 为 ad-hoc 签名；也可填 Developer ID Application / Apple Development 身份。
#                                      未设置时自动优先使用本机可用签名身份（稳定 TCC 授权），没有才回退 ad-hoc。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "${ROOT}"

CONFIGURATION="${CONFIGURATION:-release}"
APP_NAME="SayDo"
VERSION="${SAYDO_VERSION:-0.1.0}"
BUILD_NUMBER="${SAYDO_BUILD:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}"
if [[ -n "${SAYDO_SIGN_IDENTITY:-}" ]]; then
    SIGN_IDENTITY="${SAYDO_SIGN_IDENTITY}"
else
    # 未显式指定时优先使用本机稳定的代码签名身份：ad-hoc 签名包含二进制 CDHash，
    # 每次重建都会变化，导致系统 TCC（辅助功能/屏幕录制）授权反复失效。
    DETECTED_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development:|Developer ID Application:/ { print $2; exit }')"
    if [[ -z "${DETECTED_IDENTITY}" ]]; then
        # 本机自签名身份（不经过 Apple 信任链，但满足 codesign + 稳定 TCC 要求）。
        DETECTED_IDENTITY="$(security find-identity -p codesigning 2>/dev/null | awk -F'"' '/SayDo Local Signing|SayClick Local Signing/ { print $2; exit }')"
    fi
    SIGN_IDENTITY="${DETECTED_IDENTITY:--}"
fi

echo "==> 构建 ${APP_NAME}（${CONFIGURATION}）"
swift build -c "${CONFIGURATION}" --disable-sandbox

BIN_DIR="$(swift build -c "${CONFIGURATION}" --disable-sandbox --show-bin-path)"
BIN_PATH="${BIN_DIR}/${APP_NAME}"
if [[ ! -x "${BIN_PATH}" ]]; then
    echo "error: 找不到可执行文件 ${BIN_PATH}" >&2
    exit 1
fi

APP_DIR="${ROOT}/dist/${APP_NAME}.app"
echo "==> 组装 ${APP_DIR}"
rm -rf "${APP_DIR}"
mkdir -p "${APP_DIR}/Contents/MacOS" "${APP_DIR}/Contents/Resources"

cp "${BIN_PATH}" "${APP_DIR}/Contents/MacOS/${APP_NAME}"
cp "${ROOT}/Resources/Info.plist" "${APP_DIR}/Contents/Info.plist"
cp "${ROOT}/Resources/${APP_NAME}.icns" "${APP_DIR}/Contents/Resources/${APP_NAME}.icns"

PLIST_BUDDY="/usr/libexec/PlistBuddy"
"${PLIST_BUDDY}" -c "Set :CFBundleShortVersionString ${VERSION}" "${APP_DIR}/Contents/Info.plist"
"${PLIST_BUDDY}" -c "Set :CFBundleVersion ${BUILD_NUMBER}" "${APP_DIR}/Contents/Info.plist"
printf 'APPL????' > "${APP_DIR}/Contents/PkgInfo"

# SwiftPM 资源包（当前没有；保留以便后续加入音效、图标等资源）。
shopt -s nullglob
for bundle in "${BIN_DIR}"/*.bundle; do
    cp -R "$bundle" "${APP_DIR}/Contents/Resources/"
done
shopt -u nullglob

# Hardened Runtime（--options runtime）下访问麦克风必须声明 audio-input entitlement，
# 否则 AVCaptureDevice.requestAccess 会立即返回拒绝且不弹系统授权窗口。
ENTITLEMENTS="${ROOT}/Resources/SayDo.entitlements"
if [[ "${SIGN_IDENTITY}" == "-" ]]; then
    echo "==> Ad-hoc 签名（重建后系统会视为新应用，需要重新授权）"
    codesign --force --sign - --timestamp=none --entitlements "${ENTITLEMENTS}" "${APP_DIR}"
elif [[ "${SIGN_IDENTITY}" == Developer\ ID\ Application* ]]; then
    echo "==> 使用签名身份：${SIGN_IDENTITY}"
    codesign --force --options runtime --timestamp --sign "${SIGN_IDENTITY}" --entitlements "${ENTITLEMENTS}" "${APP_DIR}"
else
    echo "==> 使用签名身份：${SIGN_IDENTITY}（稳定授权，重建后无需重新授权）"
    # 本机自签名证书不在 Apple 信任链内，开启 Hardened Runtime 后系统校验钥匙串 ACL 会失败，
    # 每次读取 API Key 都会弹出“请输入登录钥匙串密码”对话框并卡住启动，因此本机签名不加 --options runtime。
    # 没有 Hardened Runtime 时麦克风权限由 TCC 正常管理，entitlement 仍然保留。
    codesign --force --timestamp=none --sign "${SIGN_IDENTITY}" --entitlements "${ENTITLEMENTS}" "${APP_DIR}"
fi

codesign --verify --strict "${APP_DIR}"
plutil -lint "${APP_DIR}/Contents/Info.plist"

BUNDLE_ID="$("${PLIST_BUDDY}" -c "Print :CFBundleIdentifier" "${APP_DIR}/Contents/Info.plist")"
echo "==> 已生成 ${APP_DIR}"
echo "    Bundle ID: ${BUNDLE_ID}"
echo "    版本: ${VERSION} (${BUILD_NUMBER})"
echo "    运行: open \"${APP_DIR}\""
echo "    测试运行（从 .env.local/环境变量读取密钥，不弹钥匙串密码框）: ./scripts/run_app.sh"
echo "    提示: 首次运行请在“权限与引导”里授予辅助功能与屏幕录制权限。"

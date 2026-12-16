#!/bin/bash
# 构建并打包 Space Helper.app。
#
# 签名策略：
#   1. 指定了 SIGN_IDENTITY 或发现有效的 "SpaceHelper Local Signing" 身份时用证书签名。
#      输出指定要求，便于验证升级包的签名连续性和实际访问权限。
#   2. 否则回退 ad-hoc 签名。此时指定要求是 cdhash，每次重建都会变，
#      macOS 会把新包当成新应用，需要重新授权完全磁盘访问。
#
# 创建证书：Scripts/create_signing_cert.sh
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="${SPACE_HELPER_BUILD_DIR:-$PROJECT_ROOT/build}/Space Helper.app"
CONTENTS="$APP_DIR/Contents"
DEFAULT_IDENTITY="SpaceHelper Local Signing"
INFO_PLIST="$PROJECT_ROOT/Resources/SpaceHelperApp-Info.plist"

cd "$PROJECT_ROOT"
if [[ "${SPACE_HELPER_RESTRICTED_MONITOR:-0}" == 1 ]]; then
    if [[ "${SPACE_HELPER_DAILY_MONITOR:-0}" != 1 || -n "${SPACE_HELPER_PREVIEW_DATA_DIR:-}" ]]; then
        echo '受限目录统计仅支持带普通后台服务的日用包。' >&2
        exit 1
    fi
    export SPACE_HELPER_RESTRICTED_MONITOR=1
fi
# Swift Build can use the deployment target as the linked SDK version.
# macOS uses the linked SDK version to select SwiftUI compatibility behavior.
MIN_MACOS_VERSION="$(/usr/libexec/PlistBuddy -c 'Print LSMinimumSystemVersion' "$INFO_PLIST")"
MACOS_SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)"
# SWIFT_FLAGS 用于在受限环境（例如 CI 沙箱）追加构建参数，正常构建留空
# shellcheck disable=SC2086
swift build -c release ${SWIFT_FLAGS:-} \
    -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    -Xlinker -platform_version -Xlinker macos -Xlinker "$MIN_MACOS_VERSION" -Xlinker "$MACOS_SDK_VERSION"
APP_BINARY=".build/release/space-helper-app"
SPARKLE_FRAMEWORK=".build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"
test -d "$SPARKLE_FRAMEWORK"
BUILD_VERSIONS="$(xcrun vtool -show-build "$APP_BINARY")"
LINKED_SDK_VERSION="$(awk '$1 == "sdk" { print $2 }' <<< "$BUILD_VERSIONS" | sort -u)"
LINKED_MIN_VERSION="$(awk '$1 == "minos" { print $2 }' <<< "$BUILD_VERSIONS" | sort -u)"
if [ "$LINKED_SDK_VERSION" != "$MACOS_SDK_VERSION" ]; then
    printf '应用记录的 macOS SDK 版本为 %s，预期为 %s\n' "$LINKED_SDK_VERSION" "$MACOS_SDK_VERSION" >&2
    exit 1
fi
if [ "$LINKED_MIN_VERSION" != "$MIN_MACOS_VERSION" ]; then
    printf '应用记录的最低 macOS 版本为 %s，预期为 %s\n' "$LINKED_MIN_VERSION" "$MIN_MACOS_VERSION" >&2
    exit 1
fi
"$APP_BINARY" --check-settings-layout
rm -rf "$APP_DIR"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources" "$CONTENTS/Frameworks"
cp "$APP_BINARY" "$CONTENTS/MacOS/space-helper-app"
# Remove debug records that can contain absolute paths from the build machine.
xcrun strip -S "$CONTENTS/MacOS/space-helper-app"
cp "$INFO_PLIST" "$CONTENTS/Info.plist"
cp Resources/fzf-LICENSE.txt "$CONTENTS/Resources/fzf-LICENSE.txt"
cp Resources/Sparkle-LICENSE.txt "$CONTENTS/Resources/Sparkle-LICENSE.txt"
cp Sources/SpaceHelperApp/Resources/SpaceEmber.icns "$CONTENTS/Resources/SpaceEmber.icns"
cp -R .build/release/SpaceHelper_SpaceHelperApp.bundle "$CONTENTS/Resources/"
ditto "$SPARKLE_FRAMEWORK" "$CONTENTS/Frameworks/Sparkle.framework"
if [ -n "${SPACE_HELPER_VERSION:-}" ]; then
    plutil -replace CFBundleShortVersionString -string "$SPACE_HELPER_VERSION" "$CONTENTS/Info.plist"
fi
if [ -n "${SPACE_HELPER_BUILD:-}" ]; then
    plutil -replace CFBundleVersion -string "$SPACE_HELPER_BUILD" "$CONTENTS/Info.plist"
fi
if [ -n "${SPACE_HELPER_PREVIEW_DATA_DIR:-}" ]; then
    if [[ "$SPACE_HELPER_PREVIEW_DATA_DIR" != /* || "$SPACE_HELPER_PREVIEW_DATA_DIR" == / ]]; then
        printf '预览数据目录必须是绝对路径。\n' >&2
        exit 1
    fi
    plutil -replace CFBundleIdentifier -string com.spacehelper.SpaceHelper.preview "$CONTENTS/Info.plist"
    plutil -replace CFBundleDisplayName -string 'Space Helper 预览' "$CONTENTS/Info.plist"
    plutil -replace CFBundleName -string 'Space Helper 预览' "$CONTENTS/Info.plist"
    plutil -insert SpaceHelperPreviewDataDirectory -string "$SPACE_HELPER_PREVIEW_DATA_DIR" "$CONTENTS/Info.plist"
fi
if [ -n "${SPACE_HELPER_UPDATE_FEED:-}${SPACE_HELPER_UPDATE_KEY:-}" ]; then
    : "${SPACE_HELPER_UPDATE_FEED:?Missing Sparkle appcast URL}"
    : "${SPACE_HELPER_UPDATE_KEY:?Missing Sparkle public key}"
    plutil -insert SUFeedURL -string "$SPACE_HELPER_UPDATE_FEED" "$CONTENTS/Info.plist"
    plutil -insert SUPublicEDKey -string "$SPACE_HELPER_UPDATE_KEY" "$CONTENTS/Info.plist"
    plutil -insert SUEnableAutomaticChecks -bool true "$CONTENTS/Info.plist"
    plutil -insert SUAllowsAutomaticUpdates -bool false "$CONTENTS/Info.plist"
fi
plutil -lint "$CONTENTS/Info.plist"

IDENTITY="${SIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ]; then
    IDENTITY_QUERY=(security find-identity -v -p codesigning)
    if [ -n "${SIGN_KEYCHAIN:-}" ]; then
        IDENTITY_QUERY+=("$SIGN_KEYCHAIN")
    fi
    if "${IDENTITY_QUERY[@]}" 2>/dev/null | grep -F "\"$DEFAULT_IDENTITY\"" >/dev/null; then
        IDENTITY="$DEFAULT_IDENTITY"
    fi
fi

if [ -n "$IDENTITY" ] && [ "$IDENTITY" != '-' ]; then
    SIGN=(codesign --force --sign "$IDENTITY" --timestamp=none)
    # SIGN_KEYCHAIN 只在证书不在默认搜索列表时使用（例如测试用临时钥匙串）
    if [ -n "${SIGN_KEYCHAIN:-}" ]; then
        SIGN+=(--keychain "$SIGN_KEYCHAIN")
    fi
    SIGNING_MODE="certificate"
else
    SIGN=(codesign --force --sign -)
    SIGNING_MODE="adhoc"
fi

if [[ "${SPACE_HELPER_DAILY_MONITOR:-0}" == 1 ]]; then
    if [[ "$SIGNING_MODE" != certificate ]]; then
        echo '独立后台服务需要固定签名证书。' >&2
        exit 1
    fi
    identifier="$(plutil -extract CFBundleIdentifier raw "$CONTENTS/Info.plist")"
    plutil -insert SpaceHelperDailyMonitor -bool true "$CONTENTS/Info.plist"
    if [[ "${SPACE_HELPER_RESTRICTED_MONITOR:-0}" == 1 ]]; then
        [[ "$identifier" == "com.spacehelper.SpaceHelper" ]] || exit 1
        plutil -insert SpaceHelperRestrictedMonitor -bool true "$CONTENTS/Info.plist"
        mkdir -p "$CONTENTS/Library/Helpers"
        daemon="$CONTENTS/Library/Helpers/space-helper-privileged"
        cp .build/release/space-helper-privileged "$daemon"
        xcrun strip -S "$daemon"
        "${SIGN[@]}" --options runtime --identifier "$identifier.privileged" "$daemon"
        python3 Scripts/monitor_service.py "$APP_DIR" "$identifier" privileged
        plutil -lint "$CONTENTS/Library/LaunchDaemons/$identifier.privileged.plist"
    fi
    indexer="$CONTENTS/MacOS/space-helper-indexer"
    # shellcheck disable=SC2086
    SPACE_HELPER_INDEXER_ONLY=1 swift build -c release ${SWIFT_FLAGS:-} --product space-helper-indexer
    cp .build/release/space-helper-indexer "$indexer"
    xcrun strip -S "$indexer"
    if otool -L "$indexer" | grep -q 'Sparkle.framework'; then
        echo 'The background service must not link Sparkle.' >&2
        exit 1
    fi
    "${SIGN[@]}" --options runtime --identifier "$identifier.indexer" "$indexer"
    python3 Scripts/monitor_service.py "$APP_DIR" "$identifier" indexer
    plutil -lint "$CONTENTS/Library/LaunchAgents/$identifier.indexer.plist"
fi

FRAMEWORK="$CONTENTS/Frameworks/Sparkle.framework"
SPARKLE_VERSION="$FRAMEWORK/Versions/Current"
"${SIGN[@]}" --preserve-metadata=identifier,entitlements \
    "$SPARKLE_VERSION/Autoupdate" "$SPARKLE_VERSION/Updater.app" \
    "$SPARKLE_VERSION/XPCServices/Downloader.xpc" "$SPARKLE_VERSION/XPCServices/Installer.xpc" "$FRAMEWORK"
"${SIGN[@]}" "$APP_DIR"

codesign --verify --deep --strict --verbose=2 "$APP_DIR"
printf 'app: %s\n' "$APP_DIR"
printf 'signing: %s\n' "$SIGNING_MODE"
codesign -d -r- "$APP_DIR" 2>&1 | sed -n 's/^#* *designated => /designated: /p'
if [ "$SIGNING_MODE" = "adhoc" ]; then
    printf 'warning: ad-hoc 签名的指定要求是 cdhash，重建后需要重新授权完全磁盘访问\n'
    printf 'warning: 运行 Scripts/create_signing_cert.sh 可改用固定证书签名\n'
fi
